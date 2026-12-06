---
title: "Jekyll Chirpy 블로그에 이중 빌드 방식의 한영 다국어 구조 구축하기"
description: "jekyll-polyglot 플러그인 없이 Jekyll의 collections_dir와 이중 빌드, rsync 병합, 상호 hreflang, 자동 검증으로 Chirpy 다국어 블로그를 구현한 과정을 정리합니다."
date: 2026-11-29 02:30:00 +0900
tags: [jekyll, chirpy, github-pages, seo, github-actions]
alt_url: /en/posts/jekyll-chirpy-multilingual-dual-build/
mermaid: true
---

> Jekyll과 Chirpy 테마로 운영하는 한국어 블로그에 영어판(`/en/`)을 별도 다국어 플러그인 없이 이중 빌드 구조로 추가한 설계와 트러블슈팅 과정을 정리합니다. 설정 오버라이드, 테마 연동 시 겪은 함정, 상호 `hreflang` SEO, 그리고 GitHub Actions 자동 검증 파이프라인까지 실제 적용한 코드를 기준으로 다룹니다.

> 본 문서는 Jekyll 4.4, `jekyll-theme-chirpy` 7.6.0, Ruby 3.4, GitHub Pages(Actions 배포) 환경을 기준으로 작성되었습니다.
{: .prompt-info }

## 플러그인 대신 이중 빌드를 선택한 이유

Jekyll 블로그에 다국어를 도입할 때 가장 먼저 떠올리는 도구는 `jekyll-polyglot`입니다. 단일 빌드 안에서 언어별 URL 프리픽스와 번역을 처리해 주지만, Chirpy처럼 내부 레이아웃·검색 인덱스(`search.json`)·PWA 서비스 워커·로케일 파일이 촘촘하게 엮인 테마와 결합하면 이야기가 달라집니다.

실제로 검토해 보니 다국어 플러그인은 Jekyll 내부의 `Site#process`와 컬렉션 파이프라인을 깊게 패치하기 때문에, Chirpy의 탭(`_tabs`), 페이지네이션(`jekyll-paginate`), 사이트맵(`jekyll-sitemap`), 그리고 기존에 만들어 둔 커스텀 훅들과 충돌할 여지가 컸습니다. 반대로 **한국어(`/`)와 영어(`/en/`)를 독립된 Jekyll 빌드로 각각 생성한 뒤 `rsync`로 합치는 이중 빌드 방식**은 테마 코어를 거의 건드리지 않고도 언어별 검색·피드·사이트맵·로케일을 완벽하게 격리할 수 있습니다.

| 비교 항목 | `jekyll-polyglot` 단일 빌드 | `_config_en.yml` 이중 빌드 + `rsync` 병합 |
| :--- | :--- | :--- |
| **Chirpy 테마 호환성** | 테마 업데이트 시 플러그인 충돌 위험 높음 | Gem 기반 Chirpy 기본 동작을 그대로 유지 |
| **검색·RSS·사이트맵 격리** | 플러그인 설정 및 추가 커스터마이징 필요 | 언어별 `search.json`, `feed.xml`, `sitemap.xml` 자동 분리 |
| **빌드 시간** | 언어 수에 비례해 단일 프로세스 메모리·시간 증가 | 빌드 2회 실행(포스트 200편 기준 총 15~20초 수준) |
| **번역 쌍 연결 관리** | 동일 슬러그·`page_id` 기반 자동 매핑 | Front Matter `alt_url` 명시 + CI 스크립트로 상호 검증 |
| **적합한 규모** | 4~5개 이상 다국어, 번역 문서 수가 매우 많은 경우 | 2~3개 언어, 선별 번역과 독립 발행을 병행하는 기술 블로그 |

다만 이중 빌드도 만능은 아닙니다. **지원 언어가 4개 이상으로 늘어나거나 모든 글을 반드시 전 언어로 동시 동기화해야 하는 문서 사이트**에는 이중 빌드를 권하지 않습니다. 언어 수만큼 빌드와 `exclude` 동기화 대상이 늘어나고, 공통 UI 템플릿을 수정할 때마다 언어별 분기가 번잡해지기 때문입니다. 이 블로그처럼 한국어를 메인으로 두고 핵심 기술 글만 영어로 선별 번역하거나 영문 단독 글을 발행하는 구조에 가장 잘 맞습니다.

## 이중 빌드 설정과 디렉토리 구조

이중 빌드의 핵심은 Jekyll의 기본 기능인 **다중 `--config` 병합**과 **`collections_dir`**입니다. 한국어 빌드는 루트의 `_posts/`와 `_tabs/`를 읽고, 영어 빌드는 `en/_posts/`와 `en/_tabs/`를 읽도록 분리했습니다.

```mermaid
flowchart TD
    A["공통 설정 (_config.yml + _config_prod.yml)"] --> B["한국어 빌드 (baseurl: '')"]
    A --> C["영어 빌드 (+ _config_en.yml, baseurl: /en)"]
    B --> D["_site/ 루트 출력"]
    C --> E["임시 디렉토리 /tmp/_site_en"]
    E -->|"rsync (images, robots, ads 제외)"| F["_site/en/ 병합 완료"]
    D --> F
```

영어 전용 오버라이드 파일 `_config_en.yml`의 핵심 설정은 다음과 같습니다.

```yaml
# _config_en.yml
lang: en
locale: en_US
baseurl: /en
collections_dir: en
alternate_language_home: /

title: Namju's Commit Log
tagline: Engineering notes, troubleshooting, and things learned along the way.
description: Notes on backend engineering, infrastructure, and lessons from building software.

author:
  name: Namju Kim
  url: https://namju.kim/en/about/

pwa:
  enabled: false

# Jekyll은 config 병합 시 exclude 배열을 통째로 교체하므로 공통 항목을 함께 유지해야 합니다.
exclude:
  - "*.gem"
  - "*.gemspec"
  - docs
  - tools
  - README.md
  - AGENTS.md
  - LICENSE
  - _posts
  - _drafts
  - robots.txt
  - ads.txt
```

여기서 눈여겨볼 설정이 두 가지 있습니다.

첫째, **이미지 자산은 복제하지 않고 공유**합니다. 포스트 본문에서 이미지 경로를 `/assets/images/YYYY-MM-DD/name.png`처럼 루트 기준으로 작성하면, 프로덕션 빌드 시 `_config_prod.yml`의 jsDelivr CDN 설정이 한국어와 영어 빌드 모두에 동일하게 적용됩니다. 이미지 캐싱 구조는 이전에 정리한 [GitHub Pages 이미지 CDN 캐싱 설정](/posts/github-pages-image-cdn-caching/)을 그대로 재사용했습니다.

둘째, **PWA Service Worker 충돌을 막아야 합니다.** 한국어 루트(`/`)에 등록된 Service Worker가 `/en/` 요청까지 가로채 캐싱하면 영문 페이지 갱신이 꼬일 수 있습니다. `_config.yml`의 `pwa.cache.deny_paths`에 `/en`을 추가하고, `_config_en.yml`에서는 `pwa.enabled: false`로 영문 쪽 서비스 워커 중복 등록을 껐습니다.

## Chirpy 테마 연동과 실전 트러블슈팅

설계 자체는 단순하지만, 실제 Chirpy 환경에 붙여 보니 Jekyll과 Liquid의 내부 동작 때문에 세 가지 함정을 만났습니다.

### 1. 영어 빌드에서 `_tabs` 컬렉션이 통째로 사라진 문제

처음 `_config_en.yml`을 작성할 때 루트의 한국어 탭을 제외할 생각으로 `exclude` 목록에 `_tabs`를 넣었습니다. 그런데 빌드를 돌려 보니 `/en/about/`, `/en/archives/`, `/en/categories/`, `/en/tags/`가 하나도 생성되지 않았습니다.

원인은 Jekyll의 `CollectionReader`와 `EntryFilter` 동작 방식에 있습니다. `collections_dir: en`을 지정하면 Jekyll은 실제 파일을 `en/_tabs/`에서 읽지만, **컬렉션 내부 문서의 제외 여부를 판정할 때는 `collections_dir`을 제외한 상대 경로(`_tabs/about.md`)를 기준으로 `exclude`와 매칭**합니다. 즉 `_config_en.yml`에 `_tabs`를 넣으면 루트의 `_tabs/`뿐 아니라 `en/_tabs/`까지 함께 걸러져 버립니다. `_config_en.yml`의 `exclude`에서 `_tabs`를 빼고 `collections_dir: en`에 위임하자 영문 탭 4개가 정상 생성되었습니다.

### 2. Liquid 4 환경에서 언어 전환 템플릿 파싱 오류

사용자가 현재 글과 대응하는 번역 글로 바로 이동할 수 있도록 사이드바 하단에 지구본 아이콘 형태의 언어 전환 버튼을 배치했습니다. 처음 `_includes/language-switcher.html`을 작성할 때 여러 줄 조건문을 깔끔하게 쓰려고 `{% liquid ... %}` 태그를 사용했는데, 빌드 시 템플릿이 렌더링되지 않는 문제가 발생했습니다.

Jekyll 4.4가 의존하는 `liquid` 4.x 버전은 Liquid 5에서 도입된 `{% liquid %}` 태그를 지원하지 않습니다. 표준 `{%- if ... -%}` 블록으로 변경해 호환성을 확보했습니다.

```liquid
<!-- _includes/language-switcher.html -->
{%- capture alternate_path -%}{% include alternate-language-url.html %}{%- endcapture -%}
{%- if site.lang == 'en' -%}
  {%- assign alternate_lang = 'ko' -%}
  {%- assign switch_label = 'Korean' -%}
  {%- assign home_suffix = ' home' -%}
{%- else -%}
  {%- assign alternate_lang = 'en' -%}
  {%- assign switch_label = '영어' -%}
  {%- assign home_suffix = ' 홈' -%}
{%- endif -%}
{%- if alternate_path == empty -%}
  {%- assign switch_label = switch_label | append: home_suffix -%}
{%- endif -%}
<a
  id="language-switcher"
  href="{{ alternate_path | default: site.alternate_language_home | escape }}"
  hreflang="{{ alternate_lang }}"
  aria-label="{{ switch_label | escape }}"
  title="{{ switch_label | escape }}"
>
  <i class="{{ include.icon | escape }}" aria-hidden="true"></i>
</a>
```

번역 쌍이 있는 글에서는 `alt_url`로 이동하고, 번역이 없는 단독 글에서는 `site.alternate_language_home`(`/` 또는 `/en/`)으로 안전하게 폴백(fallback)되도록 구성했습니다.

### 3. 기존 커스텀 플러그인의 `collections_dir` 경로 대응

기존에 운영하던 커스텀 훅들도 다국어 경로를 인식하도록 손봐야 했습니다. 예를 들어 Git 커밋 이력에서 `last_modified_at`을 추출하는 `_plugins/posts-lastmod-hook.rb`는 원래 `_posts` 경로만 하드코딩해 조회하고 있었습니다. 영어 빌드에서는 `post.relative_path`가 여전히 `_posts/...`로 반환되기 때문에, `site.config['collections_dir']`가 비어 있지 않으면 앞단에 `en`을 붙여 실제 Git 추적 경로(`en/_posts/...`)와 맞춰 주어야 합니다.

```ruby
# _plugins/posts-lastmod-hook.rb (핵심 발췌)
collections_dir = site.config['collections_dir']
posts_dir = collections_dir.empty? ? '_posts' : File.join(collections_dir, '_posts')

site.posts.docs.each do |post|
  rel_path = collections_dir.empty? ? post.relative_path : File.join(collections_dir, post.relative_path)
  if commit_counts[rel_path] > 1 && latest_dates[rel_path]
    post.data['last_modified_at'] = latest_dates[rel_path]
  end
end
```

참고로 [폴더 경로 기반 카테고리 자동 주입 훅](/posts/jekyll-folder-based-category-auto-injection/)은 `post.relative_path`가 `_posts/{대분류}/{중분류}/...` 형태를 유지해 준 덕분에 별도 수정 없이 `en/_posts/`에서도 그대로 동작했습니다. 추가로 영문 포스트가 0편인 초기 시점에 빈 화면이 노출되지 않도록 `_plugins/english-empty-pages-hook.rb`를 두어 안내 문구를 띄우도록 처리했습니다.

## 다국어 SEO와 상호 hreflang 설계

구글 등 검색엔진이 한국어 글과 영어 글을 중복 콘텐츠가 아닌 **언어별 대체 버전**으로 인식하려면, 양쪽 페이지의 `<head>`에 서로를 가리키는 상호 `hreflang` 링크가 반드시 필요합니다.

Chirpy 테마는 `_includes/head.html`을 통째로 덮어쓰지 않고도 `<head>` 끝에 태그를 주입할 수 있는 공식 확장 포인트 `_includes/metadata-hook.html`을 제공합니다. 먼저 현재 페이지의 대응 언어 경로를 계산하는 파셜을 분리했습니다.

```liquid
<!-- _includes/alternate-language-url.html -->
{%- if page.alt_url -%}
  {{- page.alt_url -}}
{%- elsif page.layout == 'home' -%}
  {%- assign home_path = page.url | strip_index -%}
  {%- if home_path == '/' -%}
    {{- site.alternate_language_home -}}
  {%- endif -%}
{%- endif -%}
```

이 파셜을 `_includes/metadata-hook.html`에서 호출해 번역 쌍이 존재할 때만 `ko`, `en`, `x-default` 세 개의 `<link rel="alternate">` 태그를 출력합니다.

```liquid
<!-- _includes/metadata-hook.html (다국어 SEO 발췌) -->
{%- capture alternate_path -%}{% include alternate-language-url.html %}{%- endcapture -%}
{% if alternate_path != empty %}
  {% assign current_url = page.url | absolute_url | strip_index %}
  {% assign alternate_url = site.url | append: alternate_path %}
  {% if site.lang == 'en' %}
    {% assign english_url = current_url %}
    {% assign korean_url = alternate_url %}
  {% else %}
    {% assign english_url = alternate_url %}
    {% assign korean_url = current_url %}
  {% endif %}
  <link rel="alternate" hreflang="ko" href="{{ korean_url | escape }}">
  <link rel="alternate" hreflang="en" href="{{ english_url | escape }}">
  <link rel="alternate" hreflang="x-default" href="{{ korean_url | escape }}">
{% endif %}
```

각 번역 쌍의 Front Matter에는 도메인 루트 기준 경로를 상호 선언합니다. 지금 읽고 계신 이 포스트 역시 한국어 원문에는 `alt_url: /en/posts/jekyll-chirpy-multilingual-dual-build/`가, 영어판에는 `alt_url: /posts/jekyll-chirpy-multilingual-dual-build/`가 서로 연결되어 있습니다.

마지막으로 루트 `robots.txt`에 한국어와 영어 사이트맵을 나란히 명시해 크롤러가 양쪽 인덱스를 모두 수집할 수 있게 했습니다.

```text
# robots.txt
User-agent: *
Disallow: /norobots/

Sitemap: https://namju.kim/sitemap.xml
Sitemap: https://namju.kim/en/sitemap.xml
```

## GitHub Actions 병합 파이프라인과 자동 검증

로컬과 CI에서 빌드 과정이 어긋나지 않도록 `.github/workflows/pages-deploy.yml`에서 두 빌드를 순차 실행하고 `rsync`로 최종 아티팩트를 조립합니다.

```yaml
# .github/workflows/pages-deploy.yml (빌드 및 검증 발췌)
- name: Build site
  run: |
    mkdir -p _cache
    echo "cdn: 'https://cdn.jsdelivr.net/gh/${{ github.repository }}@${{ github.sha }}'" > _config_ci.yml
    en_dest=$(mktemp -d "$RUNNER_TEMP/jekyll-en.XXXXXX")
    bundle exec jekyll build -d "$PAGES_DEST" --config _config.yml,_config_prod.yml,_config_ci.yml
    bundle exec jekyll build -d "$en_dest" --config _config.yml,_config_prod.yml,_config_ci.yml,_config_en.yml
    rsync -a --exclude='/assets/images/' --exclude='/robots.txt' --exclude='/ads.txt' "$en_dest/" "$PAGES_DEST/en/"
  env:
    JEKYLL_ENV: "production"
    PAGES_DEST: "_site${{ steps.pages.outputs.base_path }}"

- name: Test site
  run: |
    bundle exec htmlproofer _site \
      --disable-external \
      --ignore-urls "/^http:\/\/127.0.0.1/,/^http:\/\/0.0.0.0/,/^http:\/\/localhost/"

- name: Verify multilingual output
  run: python3 tools/check-multilingual.py "$PAGES_DEST"
  env:
    PAGES_DEST: "_site${{ steps.pages.outputs.base_path }}"
```

`rsync` 단계에서 `/assets/images/`, `/robots.txt`, `/ads.txt`를 제외하는 이유는 두 가지입니다. 이미지가 `_site/en/assets/images/`로 중복 복사되면 Pages 아티팩트 용량이 두 배로 불어나고, `/en/robots.txt`나 `/en/ads.txt` 같은 불필요한 루트 전용 파일이 하위 경로에 남는 것도 깔끔하지 않기 때문입니다.

다국어 구조에서 가장 자주 발생하는 운영 실수는 **한쪽 글에만 `alt_url`을 적거나 오타를 내어 상호 `hreflang`이 깨지는 경우**입니다. 이를 사람이 매번 눈으로 확인하지 않도록 Python 표준 라이브러리만으로 작성한 `tools/check-multilingual.py`를 CI에 붙였습니다. 이 스크립트는 빌드된 전체 HTML을 파싱해 다음 항목을 자동으로 검증합니다.

1. 모든 HTML의 `<html lang="...">`과 영문 페이지의 `og:locale`(`en_US`) 일치 여부
2. `hreflang`이 선언된 모든 페이지가 `ko`, `en`, `x-default` 3종을 갖추고, 반대편 페이지가 실제로 존재하며 **서로 동일한 `hreflang` 쌍을 반환하는지(상호 참조)** 검증
3. `canonical` URL과 `noindex` 페이지가 `hreflang` 또는 `sitemap.xml`에 섞이지 않았는지 확인
4. 사이드바 `#language-switcher` 링크가 유효한 대상 경로를 가리키는지 검증
5. 영문 `search.json`의 모든 URL이 `/en/posts/`로 시작하고 실제 파일로 존재하는지 확인
6. 루트 `swconf.js`의 캐시 제외 목록에 `/en`이 포함되어 있고, 영문 페이지에 PWA 스크립트(`/en/app.min.js`)가 로드되지 않았는지 확인

로컬에서도 아래 명령으로 CI와 동일한 검증을 바로 실행할 수 있습니다.

```bash
rm -rf /tmp/_site /tmp/_site_en
JEKYLL_ENV=production bundle exec jekyll build -d /tmp/_site --config _config.yml,_config_prod.yml
JEKYLL_ENV=production bundle exec jekyll build -d /tmp/_site_en --config _config.yml,_config_prod.yml,_config_en.yml
rsync -a --exclude='/assets/images/' --exclude='/robots.txt' --exclude='/ads.txt' /tmp/_site_en/ /tmp/_site/en/
python3 tools/check-multilingual.py /tmp/_site
```

## 정리 및 적용 체크리스트

> 주의: `_config.yml`에 새 `exclude` 항목을 추가할 때는 반드시 `_config_en.yml`의 `exclude`도 함께 갱신해야 합니다. Jekyll은 두 설정 파일의 `exclude` 배열을 병합하지 않고 통째로 덮어쓰기 때문에, 한쪽만 수정하면 문서나 임시 파일이 영어 빌드 산출물에 그대로 노출될 수 있습니다.
{: .prompt-warning }

Jekyll Chirpy 블로그에 이중 빌드 기반 다국어 구조를 도입할 때 최종적으로 점검해야 할 항목은 다음과 같습니다.

- [ ] `_config_en.yml`에 `collections_dir: en`과 `baseurl: /en`을 설정하고, `exclude` 목록에서 `_tabs`와 `en`은 제외하지 않았는지 확인
- [ ] 루트 PWA `deny_paths`에 `/en`을 추가하고 영문 빌드에서 `pwa.enabled: false`로 Service Worker 충돌을 차단했는지 확인
- [ ] 기존 커스텀 플러그인(`_plugins/*.rb`)이 `site.config['collections_dir']`를 반영해 영문 포스트 경로를 정상 조회하는지 확인
- [ ] 번역 쌍 양쪽 Front Matter에 도메인 루트 기준 `alt_url`을 상호 선언하고, `robots.txt`에 두 사이트맵을 모두 등록했는지 확인
- [ ] CI 파이프라인에서 `htmlproofer`와 별도로 상호 `hreflang`, `og:locale`, 영문 `search.json`을 검증하는 자동화 스크립트를 실행하는지 확인

### 참고 자료

{% linkpreview "https://jekyllrb.com/docs/configuration/options/" %}

{% linkpreview "https://developers.google.com/search/docs/specialty/international/localized-versions" %}
