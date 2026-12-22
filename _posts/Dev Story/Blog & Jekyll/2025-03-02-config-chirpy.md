---
title: Chirpy 테마 핵심 환경 설정하기 (_config.yml)
description: Jekyll Chirpy 테마의 기본 브랜딩, 다국어/타임존 설정, utterances 댓글 위젯 및 GoatCounter 방문자 통계 연동까지 핵심 설정을 마스터합니다.
date: 2025-03-02 12:00:00 +0900
tags: [jekyll, chirpy, github-pages, configuration, blog]
alt_url: /en/posts/config-chirpy/
mermaid: true
image:
  path: /assets/images/2025-03-02/sidebar-profile-config.png
  alt: Chirpy 테마 사이드바 프로필 및 소셜 링크 설정 화면
---

> Jekyll Chirpy 테마의 전체 동작과 브랜딩은 프로젝트 루트의 `_config.yml` 파일 하나로 제어됩니다. 블로그 개설 직후 반드시 진행해야 하는 사이트 기본 정보, 다국어/타임존, 댓글 위젯, 방문자 분석 도구 연동법을 정리합니다.

---

## 1. Chirpy 설정의 중심, `_config.yml`

Jekyll에서 `_config.yml`은 빌드 시점에 전역 `site` Liquid 객체를 채우는 핵심 구성 파일입니다. Chirpy의 레이아웃, `jekyll-seo-tag`가 생성하는 메타태그, RSS 피드, 사이드바 프로필과 소셜 링크까지 거의 모든 전역 동작이 이 파일의 키값을 참조합니다.

초기 `chirpy-starter` 템플릿의 `_config.yml`에는 200줄이 넘는 주석과 선택 옵션이 한꺼번에 들어 있어 처음 열었을 때 어디부터 손대야 할지 막막하기 쉽습니다. 모든 옵션을 한 번에 건드리기보다, 블로그를 '내 공간'으로 전환하는 데 꼭 필요한 **4가지 핵심 영역(브랜딩·로케일, 사이드바 프로필, 댓글, 방문자 분석)**부터 순차적으로 정리하는 편이 안전합니다.

| 설정 블록 | 주요 키 | 적용 범위 | 비고 |
| :--- | :--- | :--- | :--- |
| **로케일 · 브랜딩** | `lang`, `timezone`, `title`, `url` | `<html lang>`, 날짜 계산, SEO·RSS | `url` 끝에 `/` 생략 필수 |
| **프로필 · 소셜** | `author`, `social.links`, `avatar` | 좌측 사이드바, JSON-LD 작성자 스키마 | 첫 번째 `links` 항목이 프로필 링크 |
| **댓글 시스템** | `comments.provider`, `utterances.repo` | 포스트 하단 댓글 위젯 | Public 저장소 및 App 설치 필요 |
| **방문자 분석** | `analytics`, `pageviews.provider` | 조회수 표시, 트래픽 수집 스크립트 | `JEKYLL_ENV=production`에서만 주입 |

```mermaid
flowchart TD
    A["_config.yml"] --> B["1. 사이트 메타데이터 & 로케일 (KST)"]
    A --> C["2. 사이드바 프로필 & 소셜 링크"]
    A --> D["3. 독자 소통 (Utterances 댓글)"]
    A --> E["4. 웹 분석 도구 (GoatCounter / GA4)"]
```

> `_config.yml`은 `bundle exec jekyll serve --livereload` 실행 중에 자동 반영되지 않습니다. 설정을 수정한 뒤에는 로컬 서버를 중단하고 다시 시작해야 변경 사항이 적용됩니다.
{: .prompt-info }

---

## 2. 블로그 기본 정보 및 다국어/타임존 설정

블로그의 제목과 소개 문구, 그리고 한국어 환경에 맞는 언어 코드 및 시간대를 지정합니다.

### 1) 다국어 및 한국 시간대 (KST) 지정
Chirpy는 다국어 사전(`_data/locales/`)을 내장하고 있어 `lang`을 변경하는 것만으로 버튼 텍스트, 날짜 표기, 읽기 시간 안내 등이 해당 언어로 자동 현지화됩니다:

```yaml
# _config.yml
lang: ko
timezone: Asia/Seoul
```

- `lang: ko`: 사이트의 기본 UI 언어를 한국어로 설정합니다.
- `timezone: Asia/Seoul`: 포스트 작성 일자(`date`)를 대한민국 표준시(KST, UTC+9) 기준으로 정확하게 계산합니다.

### 2) 사이트 브랜딩 정보
블로그의 타이틀과 한 줄 태그라인, 대표 설명을 정의합니다:

```yaml
# _config.yml
title: 남주의 커밋로그
tagline: 배운 것과 고민한 것을 기록하는 공간
description: >
  백엔드 엔지니어링, 아키텍처 고민, 그리고 오픈소스 블로그 운영 기록을 담는 기술 아카이브입니다.
url: "https://namju.kim" # 배포할 도메인 주소 (슬래시 제외)
```

> `url` 값 끝에 슬래시(`/`)를 붙이지 않도록 주의합니다(`"https://namju.kim/"` 대신 `"https://namju.kim"`). Jekyll이 `/`로 시작하는 내부 경로와 `site.url`을 결합할 때 이중 슬래시(`https://namju.kim//posts/...`)가 만들어져 canonical URL과 OpenGraph 이미지 경로가 깨질 수 있습니다.
{: .prompt-warning }

---

## 3. 사이드바 프로필 및 소셜 링크 연동

Chirpy의 좌측 사이드바는 블로그의 첫인상을 결정짓는 중요한 요소입니다. 작성자 정보와 GitHub, LinkedIn 등 외부 채널을 연동합니다.

```yaml
# _config.yml
# 소셜 공유 및 메타데이터용 기본 작성자
author:
  name: 김남주
  twitter: # 트위터 핸들이 있다면 입력

# 사이드바 프로필 및 아바타 링크
social:
  name: 김남주
  email: contact@namju.kim
  links:
    - https://github.com/cmsong111       # 첫 번째 링크는 프로필 이름 클릭 시 이동할 URL
    - https://www.linkedin.com/in/kimnamju/
```

- 사이드바 아바타 이미지는 `_config.yml`의 `avatar: /assets/img/avatar.png` 설정을 통해 지정하거나, GitHub 프로필 이미지를 자동으로 연동할 수 있습니다.

![Chirpy 사이드바 프로필 및 소셜 연동 화면](/assets/images/2025-03-02/sidebar-profile-config.png)
_그림 1. 작성자 메타데이터, 아바타 이미지, 소셜 링크가 적용된 Chirpy 사이드바 화면._

위 설정을 적용하면 사이드바 하단에 GitHub 옥토캣 아이콘과 LinkedIn 아이콘이 활성화되며, 독자가 작성자의 다른 채널로 손쉽게 이동할 수 있게 됩니다.

---

## 4. 독자 소통을 위한 댓글 시스템 (Utterances 연동)

기술 블로그의 피드백과 질문을 주고받기 위해 댓글 시스템이 필수적입니다.

Chirpy는 Disqus, Giscus, Utterances 세 가지 댓글 프로바이더를 기본 지원합니다. 각 방식은 저장소 구조와 독자 접근성에서 뚜렷한 차이가 있습니다.

| 프로바이더 | 저장 백엔드 | 장점 | 트레이드오프 |
| :--- | :--- | :--- | :--- |
| **Utterances** | GitHub Issues | 가볍고 광고 없음, 마크다운·코드 블록 지원 | GitHub 계정 필수, 저장소 Issues와 댓글이 섞임 |
| **Giscus** | GitHub Discussions | 대댓글(스레드)과 이모지 반응 지원, Issues와 분리 | GitHub 계정 필수, 저장소 Discussions 활성화 필요 |
| **Disqus** | 외부 SaaS | 비개발자도 소셜 로그인으로 댓글 작성 가능 | 무거운 스크립트, 추적 쿠키, 무료 플랜 광고 노출 |

### Utterances를 쓰지 말아야 하는 경우

주요 독자층이 GitHub 계정이 없는 비개발자라면 Utterances는 댓글 진입 장벽이 높습니다. 또한 블로그 저장소의 Issues 탭을 버그 추적이나 작업 관리 용도로 이미 활발하게 쓰고 있고, 댓글에 스레드형 대댓글과 이모지 반응까지 원한다면 **Giscus**가 더 적합합니다. 저는 개발자 독자 비중이 높고 설정이 가장 단순한 **Utterances**를 선택했습니다.

### Step 1. Utterances GitHub App 설치
1. [Utterances GitHub App](https://github.com/apps/utterances) 페이지에 접속하여 `Install`을 클릭합니다.
2. 댓글이 저장될 블로그 저장소(Public 저장소여야 함)를 선택하여 권한을 승인합니다.

### Step 2. `_config.yml` 설정 추가
`comments` 블록의 provider를 `utterances`로 지정하고 저장소명을 입력합니다:

```yaml
# _config.yml
comments:
  provider: utterances # [disqus | giscus | utterances]
  utterances:
    repo: cmsong111/blog # [사용자ID/저장소명]
    issue_term: pathname # 게시글의 URL 경로를 Issue 제목으로 매핑
```

설정 후 게시글 하단으로 스크롤하면 GitHub 로그인 버튼과 함께 단정한 댓글 입력 창이 나타납니다.

![Utterances 댓글 위젯 적용 화면](/assets/images/2025-03-02/utterances-comments-widget.png)
_그림 2. 게시글 하단에 연동된 GitHub 로그인 기반 Utterances 댓글 위젯._

---

## 5. 방문자 분석 및 통계 연동 (GoatCounter & GA4)

어떤 글이 독자들에게 가장 유익했는지, 유입 경로가 어떻게 되는지 파악하기 위해 웹 분석 도구를 연동합니다.

### 1) 프라이버시 친화적인 조회수 통계 (GoatCounter)
Chirpy는 쿠키 배너가 필요 없는 경량 웹 분석 서비스인 [GoatCounter](https://www.goatcounter.com/)를 기본 탑재하고 있습니다. 포스트 상단에 실시간 조회수(Pageviews)를 표시할 수 있는 유용한 도구입니다:

```yaml
# _config.yml
analytics:
  goatcounter:
    id: cmsong111 # GoatCounter 가입 시 생성한 계정 ID

pageviews:
  provider: goatcounter # 포스트 상단 조회수 표시 활성화
```

### 2) 상세 트래픽 분석 (Google Analytics 4)
보다 정밀한 사용자 유입 경로와 체류 시간을 확인하고 싶다면 구글 애널리틱스(GA4)를 함께 연동할 수 있습니다:

```yaml
# _config.yml
analytics:
  google:
    id: G-W5RVQ9DMZ7 # GA4 측정 ID
```

---

## 6. 운영 시 주의사항 및 체크리스트

`_config.yml`을 수정한 직후 실제 운영 환경에서 자주 마주치는 점검 포인트는 다음과 같습니다.

- **로컬 개발 서버 재시작 필수**: `jekyll serve --livereload`는 마크다운과 SCSS 변경만 감지하며 `_config.yml`은 다시 읽지 않습니다. 설정 수정 후에는 `Ctrl+C`로 서버를 내렸다가 다시 올려야 반영됩니다.
- **`JEKYLL_ENV=production` 조건 확인**: Chirpy는 로컬 미리보기 트래픽이 통계를 오염시키지 않도록 `JEKYLL_ENV=production`일 때만 GoatCounter와 GA4 스크립트를 주입합니다. 분석 스크립트 삽입 여부는 `JEKYLL_ENV=production bundle exec jekyll build` 결과물에서 확인합니다.
- **다음 확장 작업 분리**: 기본 `_config.yml`이 안정적으로 동작한 뒤에는 [커스텀 도메인 및 HTTPS 연결](/posts/github-pages-custom-domain-https/), [검색엔진 등록과 OpenGraph 설정](/posts/jekyll-seo-search-consoles-social-preview/), [우측 목차(TOC) 항상 펼침 고정](/posts/chirpy-toc-always-open/)으로 단계를 나누어 적용하는 편이 원인 파악에 유리합니다.

### 환경 설정 점검 체크리스트

- [ ] `lang`, `timezone`, `title`, `tagline`, `description`, `url`(끝 슬래시 제외) 입력 완료
- [ ] `author`, `social.links`, `avatar` 설정 후 사이드바 프로필과 링크 동작 확인
- [ ] Public 저장소에 Utterances GitHub App 설치 및 `issue_term: pathname` 지정 완료
- [ ] GoatCounter 또는 GA4 측정 ID를 추가하고 프로덕션 빌드 HTML에서 스크립트 주입 확인

### 참고 자료

{% linkpreview "https://jekyllrb.com/docs/configuration/options/" %}
{% linkpreview "https://utteranc.es/" %}
{% linkpreview "https://www.goatcounter.com/" %}
