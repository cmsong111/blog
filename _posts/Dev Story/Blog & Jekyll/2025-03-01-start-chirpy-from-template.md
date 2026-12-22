---
title: Chirpy 테마로 GitHub Pages 블로그 시작하기
description: Jekyll Chirpy Starter 템플릿을 사용하여 GitHub Pages 기반의 정적 블로그를 생성하고, GitHub Actions 자동 배포 파이프라인을 구축하는 전체 과정을 다룹니다.
date: 2025-03-01 12:00:00 +0900
tags: [jekyll, chirpy, github-pages, github-actions, blog]
alt_url: /en/posts/start-chirpy-from-template/
mermaid: true
image:
  path: /assets/images/2025-03-01/chirpy-home-card-preview.png
  alt: Jekyll Chirpy 테마 초기 홈 화면
---

> 개발자의 성장을 기록하고 기술적인 고민을 아카이빙하기 위해 GitHub Pages와 Jekyll Chirpy 테마를 선택하여 첫 기술 블로그를 개설하고 자동 배포를 구축한 과정을 공유합니다.

---

## 1. 블로그 플랫폼 선택의 고민

개발을 시작하면서 배운 지식과 프로젝트 트러블슈팅 경험을 기록할 플랫폼을 찾기 위해 여러 선택지를 검토했습니다.

| 플랫폼 | 장점 | 단점 | 비용 |
| :--- | :--- | :--- | :---: |
| **GitHub Pages** | • Git 기반 버전 관리<br>• 무제한 코드 커스터마이징<br>• 마크다운(Markdown) 네이티브 | • 초기 설정 및 빌드 환경 러닝커브<br>• 플러그인 의존성 관리 필요 | **무료** |
| **Velog** | • 개발자 친화적 기본 마크다운<br>• 간편한 글 작성 및 피드 노출 | • 자체 커스텀 도메인 불가<br>• 디자인 및 레이아웃 수정 불가 | 무료 |
| **Tistory** | • 손쉬운 관리자 UI<br>• 자체 광고 및 수익화 기능 | • 플랫폼 정책 변경 위험<br>• Git 버전 관리 미지원 | 무료 |
| **WordPress** | • 방대한 플러그인 및 테마 생태계<br>• 강력한 CMS 기능 | • 호스팅 서버 및 도메인 유지비<br>• 정기적인 보안 업데이트 관리 | 유료 |

제가 가장 중요하게 생각한 기준은 네 가지였습니다:

1. **Git 버전 관리**: 글 작성과 수정을 코드처럼 `git commit` 히스토리로 추적할 수 있는가?
2. **완전한 커스터마이징**: 레이아웃, CSS, 메타데이터를 필요에 따라 제약 없이 확장할 수 있는가?
3. **개발자 친화성**: 로컬 IDE(VS Code)에서 마크다운으로 작성하고 터미널에서 즉시 프리뷰할 수 있는가?
4. **유지비용 무료**: 트래픽이나 스토리지에 따른 호스팅 비용이 일절 들지 않는가?

이 네 가지 조건을 모두 충족하는 선택지는 **GitHub Pages**였습니다.

### GitHub Pages와 Jekyll을 피해야 하는 경우

GitHub Pages 기반 정적 블로그가 모든 상황에 맞는 것은 아닙니다. 비개발자 동료와 웹 대시보드에서 공동 편집해야 하거나, 회원 인증·폼 저장처럼 서버 사이드 상태 관리가 필요하다면 정적 호스팅만으로는 한계가 뚜렷합니다. 또한 이미 React나 TypeScript 프런트엔드 스택에 익숙하고 본문에 인터랙티브 MDX 컴포넌트를 적극 넣고 싶다면 Astro나 Next.js 기반 정적 사이트 생성기가 더 자연스럽습니다. 반면 마크다운 중심의 기술 기록과 Git 히스토리 관리가 핵심이라면 Jekyll 조합이 유지보수 부담이 가장 적습니다.

---

## 2. 왜 Chirpy 테마인가?

[Jekyll Themes](https://github.com/topics/jekyll-theme) 생태계에는 수많은 오픈소스 테마가 존재합니다. 그중에서도 **Chirpy(`jekyll-theme-chirpy`)**를 최종 선택한 이유는 다음과 같습니다:

- **완성도 높은 반응형 UI**: 데스크톱, 태블릿, 모바일 환경 모두에서 미려하게 반응하는 레이아웃.
- **다크 모드 기본 지원**: 독자의 OS 설정에 맞추거나 수동으로 전환 가능한 테마 토글 내장.
- **엔지니어링 기능 완비**: Mermaid 다이어그램, 수식(MathJax), 코드 문법 하이라이팅, 우측 목차(TOC) 기본 탑재.
- **체계적인 배포 아키텍처**: 과거의 복잡한 로컬 빌드 배포 방식에서 벗어나, **GitHub Actions 표준 워크플로우**를 공식 Starter로 지원.

---

## 3. Chirpy 스타터로 저장소 생성하기

Chirpy 테마는 테마 소스 코드 전체를 포크(Fork)하는 대신, 필요한 설정과 포스트만 깔끔하게 관리할 수 있는 **Starter 템플릿**을 공식 권장합니다.

```mermaid
flowchart TD
    A["chirpy-starter 템플릿"] -->|"Use this template"| B["username.github.io 저장소"]
    B -->|"git push"| C["GitHub Actions CI"]
    C -->|"pages-deploy.yml"| D["GitHub Pages 호스팅"]
```

### Step 1. chirpy-starter 템플릿 사용

1. 공식 [chirpy-starter 저장소](https://github.com/cotes2020/chirpy-starter/)에 접속합니다.
2. 우측 상단의 녹색 **`Use this template`** 버튼을 누르고 **`Create a new repository`**를 선택합니다.
3. 저장소 이름(Repository name)을 반드시 아래 규칙에 맞게 지정합니다:
   - 개인 루트 도메인 사용 시: **`<본인의-GitHub-아이디>.github.io`**
   - 예: `cmsong111.github.io`

> **저장소 네이밍 팁**: 저장소 이름을 `<username>.github.io`로 생성하면 서브 디렉토리 없이 `https://<username>.github.io/` 주소로 블로그가 바로 연결됩니다. 다른 이름을 사용하면 `/<repo-name>/` 하위 경로로 배포되므로 `_config.yml`의 `baseurl`을 별도로 지정해야 합니다.
{: .prompt-tip }

---

## 4. GitHub Pages 및 배포 파이프라인 구성

저장소를 생성했다면, GitHub Actions가 커밋을 감지하여 자동으로 Jekyll 사이트를 빌드하고 배포할 수 있도록 GitHub 저장소 설정을 변경해야 합니다.

### Step 1. 배포 소스를 GitHub Actions로 전환

1. 생성한 저장소의 **`Settings`** 탭으로 이동합니다.
2. 좌측 메뉴에서 **`Pages`**를 클릭합니다.
3. **`Build and deployment`** 섹션의 **`Source`** 항목을 기본값인 `Deploy from a branch`에서 **`GitHub Actions`**로 변경합니다.

![GitHub Pages 배포 소스 설정 화면](/assets/images/2025-03-18/github-pages-custom-domain-settings.png)
_그림 1. GitHub Pages 설정에서 배포 소스를 GitHub Actions로 전환하는 화면._

### Step 2. 자동 배포 워크플로우 (`pages-deploy.yml`)의 역할

`chirpy-starter` 템플릿에는 `.github/workflows/pages-deploy.yml` 파일이 이미 포함되어 있습니다. 이 파일은 `main` 브랜치에 코드가 푸시될 때마다 다음 단계들을 자동으로 실행합니다:

1. **Ruby 환경 설정**: Jekyll 구동에 필요한 Ruby 버전을 세팅합니다.
2. **의존성 설치**: `Gemfile.lock`에 명시된 Jekyll 및 테마 Gem을 설치합니다.
3. **사이트 빌드**: `bundle exec jekyll build`를 실행하여 정적 HTML/CSS 자산을 컴파일합니다.
4. **HTML 무결성 검증 (htmlproofer)**: 사이트 내 링크 깨짐, 이미지 누락, HTML 문법 오류를 사전 검사합니다.
5. **GitHub Pages 아티팩트 업로드**: 검증을 통과한 `_site` 결과물을 안전하게 배포합니다.

```yaml
# .github/workflows/pages-deploy.yml 핵심 단계 발췌
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - name: Checkout
        uses: actions/checkout@v4
        with:
          fetch-depth: 0

      - name: Setup Ruby
        uses: ruby/setup-ruby@v1
        with:
          ruby-version: 3.3
          bundler-cache: true

      - name: Build Site
        run: bundle exec jekyll build -d _site

      - name: Test site
        run: |
          bundle exec htmlproofer _site \
            --disable-external \
            --ignore-urls "/^http:\/\/127.0.0.1/,/^http:\/\/0.0.0.0/,/^http:\/\/localhost/"
```

빌드가 성공적으로 완료되면 GitHub Actions 탭에서 초록색 체크 표시와 함께 배포 URL이 활성화됩니다.

![GitHub Actions 배포 파이프라인 실행 화면](/assets/images/2025-03-01/github-actions-deploy-workflow.png)
_그림 2. GitHub Actions 탭에서 빌드와 `htmlproofer` 검증, 배포가 완료된 실행 화면._

---

## 5. 로컬 개발 환경에서 실시간 미리보기

원격 저장소에 커밋하기 전에 로컬 컴퓨터에서 글을 작성하고 디자인을 실시간으로 확인하는 개발 루프를 구성합니다.

### 1) 저장소 클론 및 의존성 설치
```bash
git clone https://github.com/<username>/<username>.github.io.git blog
cd blog
bundle install
```

### 2) 로컬 Jekyll 개발 서버 실행
```bash
bundle exec jekyll serve --livereload
```

실행 후 브라우저에서 `http://localhost:4000`에 접속하면, 마크다운 파일을 수정하고 저장할 때마다 브라우저가 자동으로 새로고침되며 변경 사항이 즉각 반영됩니다.

![Chirpy 테마 첫 화면 렌더링 확인](/assets/images/2025-03-01/chirpy-home-card-preview.png)
_그림 3. 로컬 개발 서버(`localhost:4000`)에서 렌더링된 Chirpy 테마 기본 홈 화면._

---

## 6. 운영 시 주의사항과 체크리스트

초기 배포 자체는 단순하지만, 실제 운영에 들어가기 전에 몇 가지 함정을 미리 짚어 두면 이후 테마 업그레이드나 CI 빌드 실패를 예방할 수 있습니다.

> **테마 자체를 유지보수할 목적이 아니라면 `jekyll-theme-chirpy` 원본 저장소를 직접 포크(Fork)하지 않습니다.** 원본을 통째로 포크하면 테마 내부 파일과 내 포스트가 한 저장소에 뒤섞여 향후 새 버전으로 업그레이드할 때마다 대규모 충돌이 발생합니다. `chirpy-starter` 기반의 Gem 구조를 유지하고, 수정이 필요한 파일만 선택적으로 오버라이드하는 편이 안전합니다.
{: .prompt-warning }

- **`fetch-depth: 0` 옵션 유지**: `pages-deploy.yml`의 체크아웃 단계에서 `fetch-depth: 0`을 제거하면 Git 커밋 히스토리를 읽지 못해 포스트별 `last_modified_at` 수정 일자가 깨집니다.
- **`Gemfile.lock` 플랫폼 호환성 점검**: Apple Silicon macOS에서 `bundle install`을 실행한 뒤 Ubuntu 기반 GitHub Actions 러너로 푸시할 때 플랫폼 불일치 오류가 나면 `bundle lock --add-platform x86_64-linux`로 Linux 플랫폼을 추가합니다.
- **로컬 사전 검증 습관화**: CI 단계의 `htmlproofer`는 깨진 내부 링크나 누락된 이미지 경로를 의도적으로 실패 처리합니다. 큰 수정 뒤에는 `bundle exec jekyll build`로 빌드 오류를 먼저 확인하고 푸시합니다.

### 초기 구축 점검 체크리스트

- [ ] 원본 테마 포크가 아닌 `chirpy-starter` 템플릿으로 `<username>.github.io` 저장소 생성 완료
- [ ] 저장소 `Settings → Pages`에서 배포 소스를 **GitHub Actions**로 전환 완료
- [ ] 첫 `pages-deploy.yml` 워크플로가 초록색으로 통과하고 배포 URL 접속 확인
- [ ] 로컬 환경에서 `bundle exec jekyll serve --livereload`로 실시간 미리보기 확인

기본 저장소와 자동 배포 파이프라인이 준비되었다면, 이어서 [`_config.yml` 환경 설정 가이드](/posts/config-chirpy/)에서 사이트 브랜딩, 다국어, 댓글, 방문자 통계를 구성합니다.

### 참고 자료

{% linkpreview "https://chirpy.cotes.page/posts/getting-started/" %}
{% linkpreview "https://docs.github.com/en/pages/getting-started-with-github-pages/configuring-a-publishing-source-for-your-github-pages-site" %}