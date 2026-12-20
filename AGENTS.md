# AI 에이전트 지침서 (AGENTS.md)

이 문서는 AI 어시스턴트(Antigravity, Claude Code, Copilot 등)가 **남주의 커밋로그([https://namju.kim](https://namju.kim))** 저장소에서 작업할 때 항상 준수해야 하는 **아키텍처 규칙, 스킬 연계, Git 작업 수칙**을 정의합니다.

> ⚠️ **블로그 포스트 작성·수정 시 필수 확인**
> - 포스트 작성·번역·수정·리팩토링 작업 시에는 반드시 **`blog-writing` 스킬**([.agents/skills/blog-writing/SKILL.md](.agents/skills/blog-writing/SKILL.md))과 그 하위 참조 문서(한국어: [writing-tone.md](.agents/skills/blog-writing/references/writing-tone.md), 영어: [writing-tone-en.md](.agents/skills/blog-writing/references/writing-tone-en.md))를 먼저 읽고 페르소나, 문체, Front Matter/Mermaid 규격, 상세 집필 체크리스트, QA 절차를 준수해야 합니다. (Claude Code는 `.claude/skills` 심볼릭 링크를 통해 동일한 스킬을 자동 인식합니다.)
> - **작성자 시점과 근거**. 공개 포스트 본문·요약·메타데이터·주석에 작성·번역·검수 과정의 도구나 에이전트 정보를 넣지 않습니다. 김남주의 1인칭 목소리를 유지합니다. 작성자의 경험은 확인된 기록이 있을 때만 서술하고, 재현 실험은 실행 환경에서 관찰한 결과로 소개합니다.

## 0. 기술 글 작업 오케스트레이션

메인 에이전트가 사용자 요청의 범위, 사용할 근거, 역할별 파일 소유권, 최종 QA를 관리합니다. 각 역할은 아래 스킬을 읽는 별도 서브에이전트로 실행할 수 있습니다. 전체 제작을 요청받으면 도구가 허용하는 환경에서 필요한 역할을 각각 위임합니다.

| 역할 | 스킬 | 맡는 작업과 전달물 |
| :--- | :--- | :--- |
| 리서처 | [blog-tech-research](.agents/skills/blog-tech-research/SKILL.md) | 독자 질문, 기존 글에서 빠진 답, 공식 근거, 검증할 주장과 가제를 담은 조사 보고서 |
| 코드 실험 담당 | [blog-code-experiment](.agents/skills/blog-code-experiment/SKILL.md) | 격리된 예제·테스트, 주장별 검증 상태, 재실행 명령, 로그·캡처와 한계를 담은 실험 보고서 |
| 작성자 | [blog-writing](.agents/skills/blog-writing/SKILL.md) | 확인한 근거로 작성한 KO/EN Markdown·게시용 이미지, 변경 경로와 근거 대응표 |
| 리뷰어 | [blog-review](.agents/skills/blog-review/SKILL.md) | 원고·근거·코드에 대한 독립 검수 결과, 수정 담당, 재검증과 발행 준비 판정 |

### 요청 범위와 실행 순서

- **글감 조사, 코드 실험, 기존 원고 리뷰만 요청한 경우** 해당 역할의 결과를 전달하고 마칩니다. 맞춤법이나 표현처럼 동작과 결론을 바꾸지 않는 수정은 집필 스킬로 처리합니다.
- **신규 글이나 기술 내용 개정**은 필요한 범위에서 `리서치 → 실험 → 집필 → 리뷰`로 진행합니다. 주제가 정해져 있거나 검증 기록이 이미 있다면 대상 버전과 범위가 맞는 자료를 재사용합니다. 코드·설정·명령의 동작이나 성능을 설명할 때는 집필 전에 실험 근거를 확보합니다. 설명 중심 글은 공식 문서와 해당 버전의 소스가 직접 뒷받침하는 범위로 작성할 수 있습니다.
- **번역**은 원문과 기존 실험 근거부터 읽습니다. 코드·설정·실행 조건을 바꾼 부분만 다시 실행합니다. 리뷰어는 대상 언어의 문체와 원문의 기술적 의미를 함께 검토합니다.
- **병렬 작업**은 입력과 수정 파일이 독립적인 편·실험에 적용합니다. 한·영 번역 쌍의 원고와 상호 `alt_url`, 공유 이미지에는 각각 단일 소유자를 둡니다. 실험은 조사 범위 확정 후, 집필은 필요한 근거가 나온 후, 리뷰는 원고와 근거를 받은 후 시작합니다.

### 위임과 인수인계

1. 메인 에이전트가 역할마다 저장소 절대 경로, 읽을 `AGENTS.md`와 해당 `SKILL.md`, 작업 범위·대상 언어, 입력 파일과 결과 Markdown의 절대 경로, 허용된 수정 경로를 전달합니다. 위임받은 역할은 추가 조사나 다른 역할의 수정이 필요하면 보고서에 기록합니다.
2. 조사 보고서의 검증 대상 주장에 `C1`, `C2`처럼 번호를 붙이고 실험·집필·리뷰에서 같은 번호를 사용합니다. 단계의 결과와 근거, 미확인 항목은 아래 역할별 Markdown에 기록합니다. 중단 후 재개할 때는 입력과 버전이 여전히 맞는 마지막 보고서부터 이어갑니다.
3. 리뷰는 집필에 참여하지 않은 새 서브에이전트에게 맡깁니다. Codex에서는 `fork_turns: "none"`으로 실행하고 원고·조사·실험 근거와 검수 범위를 전달합니다. 첫 검수에는 작성자의 자체 평가나 예상 수정안을 전달하지 않습니다. 리뷰어는 원고를 읽기 전용으로 다루고 재실행이 필요하면 별도 임시 경로를 사용합니다. 서브에이전트 기능이 없으면 가능한 단계를 메인이 수행하고 독립 검수 여부를 보고합니다.
4. 독자 질문·출처 문제는 리서처에게, 재현·측정·근거 부족은 실험 담당에게, 설명·번역·시각 자료 문제는 작성자에게 돌려보냅니다. 근거나 원고가 바뀌면 해당 주장과 두 언어의 관련 부분을 리뷰어가 다시 확인합니다. 핵심 문제가 남아 있고 같은 방식으로는 진행할 수 없으면 필요한 자료를 기록하고 신규 글은 `_drafts/` 또는 `en/_drafts/`에 둡니다.
5. 메인 에이전트가 최종 변경과 [품질 및 빌드 검증](#2-품질-및-빌드-검증-quality-assurance)을 확인합니다. **포스트 작성·수정 및 독립 리뷰 완료 후 명백한 수정 항목(`Medium`/`Low` 기술 보강·한영 패리티·링크·표현 수정 등)은 사용자에게 되묻지 않고 즉시 반영한 뒤 `qa_check.py` 재검증(`ERRORS: 0 / WARNINGS: 0`)까지 일괄 완료해 보고합니다.**(핵심 결론 변경이나 추가 실험이 필요한 차단(`High`) 이슈만 사용자에게 확인) 임시 코드·증거는 리뷰와 재확인이 끝날 때까지 유지하고, 끝나면 이번 작업에서 만든 임시 프로젝트와 원본 로그를 정리합니다. 역할별 Markdown과 마스킹한 재현 기록은 남깁니다. 리뷰의 발행 준비 판정은 기술·편집 평가이며, 실제 발행은 아래 Git 권한 규칙을 따릅니다.

### 역할별 Markdown 결과 파일

메인 에이전트가 작업마다 공통 작업 ID를 정합니다. 같은 역할을 병렬로 위임하면 보고서 경로가 겹치지 않도록 별도 작업 ID나 파일명을 지정합니다. 저장소 루트를 기준으로 다음 경로를 사용하고, 필요한 폴더는 첫 저장 시 만듭니다. 단독으로 스킬을 실행하는 경우에도 해당 역할의 Markdown으로 결과를 남깁니다.

| 역할 | 결과 파일 |
| :--- | :--- |
| 리서처 | `agent_research/<작업-id>/report.md` |
| 코드 실험 담당 | `agent_code/<작업-id>/report.md` |
| 작성자 | `agent_write/<작업-id>/report.md` |
| 리뷰어 | `agent_review/<작업-id>/report.md` |
| 메인 에이전트 | 여러 역할을 조율할 때 `agent_report/<작업-id>/report.md`에 단계별 결과 경로, 진행 상태, 최종 QA를 기록 |

각 역할은 작업 범위, 결과와 근거, 자료 경로, 확인하지 못한 내용, 필요한 후속 작업을 Markdown에 씁니다. 짧은 작업이나 검증 보류도 파일로 남깁니다. 저장한 파일을 다시 읽을 수 있는지 확인한 뒤 **완료 메시지에는 결과 Markdown의 절대 경로만 반환**합니다. 메인은 그 파일을 열어 다음 에이전트에게 입력 경로로 전달합니다. 수정 전 보고서와 새 보고서를 함께 보관해야 하면 해당 역할 폴더에 회차별 파일을 지정합니다. 공개 원고와 이미지는 기존 게시 경로를 사용하고 작성 보고서에서 연결합니다.

`agent_*/`는 `.gitignore`로 제외한 로컬 작업 폴더입니다. 같은 작업 공간에서는 파일 읽기와 쓰기 권한으로 접근합니다. 별도 Git 작업 트리나 원격 작업 공간으로 위임할 때는 양쪽에서 접근할 수 있는 입력과 출력 경로를 지정합니다. 한·영 Jekyll 설정에서도 위 폴더를 제외합니다.

### 다음 단계로 넘기는 조건

| 완료 단계 | 메인이 확인할 내용 | 자료가 부족할 때 |
| :--- | :--- | :--- |
| 조사 | 선정한 질문, 독자와 기존 글의 공백, 대상 버전, 실험이 필요한 주장 | 후보 추천 요청이면 우선순위를 보고합니다. 집필 범위의 대표 질문이 불명확하면 독자 근거를 확인하거나 범위를 좁힙니다. |
| 실험 | 주장별 결과, 게시용 코드와 실제 출력, 파일 경로, 실행·재현 조건과 제한 | 반증 결과도 검증된 조건으로 활용할 수 있습니다. 환경이 막혔거나 핵심 결과를 해석할 수 없으면 실험을 보완하거나 자료가 뒷받침하는 주제로 조정합니다. |
| 집필 | 대상 언어별 원고, 연결된 자산, 원고의 위치와 주장 번호 대응, 검토할 제한 | 코드·번역의 변경이 실행 조건에 영향을 주면 관련 부분만 다시 실험합니다. |
| 리뷰 | 검토한 원고와 자산 버전, 차단·주요 발견사항, 담당과 판정, 실제로 수행한 검증 | 필요한 역할에 문제를 돌려보내고 해결 여부를 재검수합니다. 최종본에는 리뷰 판정과 실제 사이트 QA 범위를 함께 기록합니다. |

### 서브에이전트 요청 형식

```text
역할과 결과물: <역할>로 작업하고 결과는 지정된 Markdown 파일에 기록합니다.
읽을 문서: <저장소 절대 경로>/AGENTS.md와 <해당 SKILL.md> 및 연결된 참조 문서.
범위: <독자 질문, 기준 버전, 언어, 대상 원고 또는 주장 번호>.
입력: <조사·실험 결과 Markdown, 원고와 이미지의 절대 경로 및 버전>. 읽을 수 없는 입력은 결과 파일에 표시합니다.
수정 경로: <허용된 파일 또는 임시 경로>. 리뷰 원고와 게시용 자산은 읽기 전용입니다.
결과 저장: <저장소 절대 경로>/agent_<역할>/<작업-id>/report.md.
완료 메시지: 저장한 Markdown의 절대 경로만 반환합니다.
```

여러 편이나 수정 회차가 있으면 `agent_report/`에서 편별로 `대표 질문 / 현재 단계 / 산출물 경로와 버전 / 미해결 항목과 담당 / 다음 확인`을 관리합니다. 재개할 때 경로와 근거가 유효한지 확인하고, 바뀐 주장과 연결된 단계만 다시 엽니다. 새 리뷰에는 해당 버전의 원고와 원본 근거의 경로를 전달합니다. 같은 문제가 반복될 때는 다음 시도에 필요한 새 증거나 조건을 정하고, 그 조건이 확보되지 않으면 보류 사유를 기록합니다.

---

## 1. 블로그 아키텍처 개요

- **엔진**: Jekyll v4.4.x + `jekyll-theme-chirpy` v7.6.0 (Gem 기반 배포)
- **런타임**: Ruby 3.4 (GitHub Actions 및 Dev Container 표준)
- **배포 환경**: GitHub Pages (`.github/workflows/pages-deploy.yml`) + 한국어(`/`)·영어(`/en/`) 이중 빌드 + 프로덕션 이미지 CDN(`_config_prod.yml`, jsDelivr)
- **개발 환경**: VS Code Dev Container (`.devcontainer/devcontainer.json`, Debian Bookworm 기반)

| 경로 | 용도 및 주의사항 |
| :--- | :--- |
| `_posts/{대분류}/{중분류}/` | 한국어 계층형 카테고리 디렉토리 구조 및 블로그 포스트 마크다운 파일 (`YYYY-MM-DD-title.md`) |
| `en/_posts/{대분류}/{중분류}/` | 영어(`/en/`) 포스트 마크다운 파일 (`_config_en.yml`의 `collections_dir: en` 기반, 번역 쌍은 양쪽 `alt_url` 상호 연결) |
| `_drafts/` · `en/_drafts/` | 미완성 초안 포스트 보관소 (프로덕션 빌드 제외) |
| `assets/images/YYYY-MM-DD/` | 포스트 이미지 자산 저장소 (`/` 경로 사용 시 한/영 빌드 모두 프로덕션 jsDelivr CDN 자동 적용) |
| `.agents/skills/` | 기술 글의 리서치·코드 실험·한/영 집필·독립 리뷰 스킬 (`.claude/skills`에서 심볼릭 링크) |
| `_config_en.yml` | 영어 사이트(`/en/`) 전용 오버라이드 설정 (`lang: en`, `locale: en_US`, `baseurl: /en`, `collections_dir: en`) |
| `_includes/metadata-hook.html` | **Chirpy 공식 확장 훅** (네이버 서치어드바이저, `hreflang`, 애드센스, linkpreview CSS, `noindex`, `BreadcrumbList` JSON-LD, 접근성·조건부 Chart.js 스크립트 주입용). **절대 `_includes/head.html`을 통째로 덮어쓰지 말 것!** |
| `_includes/linkpreview.html` | `jekyll-linkpreview` OG 지원 사이트용 미리보기 카드 템플릿 |
| `_includes/linkpreview_nog.html` | OpenGraph가 없는 사이트용 fallback 템플릿 |
| `_plugins/category-folder-hook.rb` | `_posts/{대분류}/{중분류}/` 및 `en/_posts/{대분류}/{중분류}/` 폴더 경로 기반 카테고리 자동 주입 훅 (Front Matter에 `categories` 생략) |
| `_plugins/posts-lastmod-hook.rb` | Git 커밋 히스토리 기반 `last_modified_at` 자동 주입 훅 (한/영 컬렉션 경로 자동 대응) |
| `_plugins/seo-sitemap-hook.rb` | 얇은 태그 아카이브(`/tags/*/`)·페이지네이션(`/page2+/`) `sitemap.xml` 제외 및 `noindex` 자동 주입 훅 |
| `_plugins/image-dimensions-hook.rb` | 로컬 이미지의 고유 `width`/`height` 자동 주입 훅 (CLS 방지, `fastimage` 활용) |
| `_plugins/locale-override-hook.rb` | Chirpy 테마 로케일 라벨(`post.relate_posts` 등) 인메모리 오버라이드 훅 (`ko` 전용) |
| `_plugins/english-empty-pages-hook.rb` | 영문 포스트가 0편일 때 영문 공통 목록 페이지(`home`/`archives`/`categories`/`tags`)에 빈 목록 안내 레이아웃을 적용하는 훅 |
| `_plugins/code-raw-escape-hook.rb` | 마크다운 코드 블록(`` ``` ``/`` ~~~ ``) 및 인라인 코드(`` `...` ``) 내부의 Liquid 구문(`{{`, `{%`) 자동 `raw` 이스케이프 훅 |
| `tools/check-multilingual.py` | 이중 빌드 산출물의 `lang`, `og:locale`, `canonical`, 상호 `hreflang`, 사이트맵, 사이드바 언어 전환 검증 스크립트 |

---

## 2. 품질 및 빌드 검증 (Quality Assurance)

변경 작업이 끝나면 보고 전 반드시 정적 QA, 이중 빌드, 링크·다국어 검증을 수행합니다(호스트에 Ruby 3.4가 없는 경우 Python 정적 검증을 수행하고 CI 빌드 확인 안내).

```bash
# 1. 한/영 정적 QA 검증 (Front Matter, alt_url 상호 참조, 분량, Mermaid, 이미지, 보안)
python3 .agents/skills/blog-writing/scripts/qa_check.py

# 2. 한국어 + 영어 이중 빌드 및 병합
(
  set -e
  blog_qa_dir=$(mktemp -d "${TMPDIR:-/tmp}/namju-blog-qa.XXXXXX")
  trap 'rm -rf -- "$blog_qa_dir"' EXIT
  JEKYLL_ENV=production bundle exec jekyll build -d "$blog_qa_dir/ko" --config _config.yml,_config_prod.yml
  JEKYLL_ENV=production bundle exec jekyll build -d "$blog_qa_dir/en" --config _config.yml,_config_prod.yml,_config_en.yml
  rsync -a --exclude='/assets/images/' --exclude='/robots.txt' --exclude='/ads.txt' "$blog_qa_dir/en/" "$blog_qa_dir/ko/en/"

  # 3. 내부 링크·이미지 검사(htmlproofer) 및 다국어 산출물 검증
  bundle exec htmlproofer "$blog_qa_dir/ko" \
    --disable-external \
    --ignore-urls "/^http:\/\/127.0.0.1/,/^http:\/\/0.0.0.0/,/^http:\/\/localhost/"
  python3 tools/check-multilingual.py "$blog_qa_dir/ko"
)
```

---

## 3. Git 및 작업 수칙

- **작업 브랜치**: 사용자의 요청에 따라 별도의 feature 브랜치 없이 **`main` 브랜치에서 직접 작업**합니다(단, 원격 환경에서 검토가 필요할 때는 PR 브랜치 사용 가능).
- **⚠️ 커밋(Commit) 및 업로드(Push) 권한 원칙 (환경별 구분)**:
  - **로컬 환경 (사용자 PC / Dev Container)**:
    - **AI 에이전트는 절대 직접 `git commit` 또는 `git push`를 실행하지 않습니다.**
    - 작업 및 QA 검증 완료 후 변경 파일 내역과 아래 형식의 추천 커밋 명령어만 텍스트로 제시합니다:
      ```bash
      git add -- <변경한_파일_경로>
      git commit -m "post: [작업 요약]"
      git push origin main
      ```
  - **원격 클라우드 VM 환경 (Antigravity 클라우드 세션 등)**:
    - 사용자가 직접 원격 VM의 워킹 트리에 접근할 수 없으므로, **작업 및 QA 검증 완료 후 사용자의 명시적 승인을 받아** `git commit`·`git push`(또는 브랜치 푸시 후 GitHub PR 생성)를 대행할 수 있습니다.
    - 단, 승인 없이 임의로 커밋·푸시하지 않으며 커밋 전 변경 파일 목록과 커밋 메시지를 투명하게 안내합니다.
- **커밋 메시지 작성 원칙 (영문 접두사 + 한글 요약)**:
  - 형식: `<prefix>: <한글 작업 요약>` (접두사는 영문 소문자 고정, 요약은 간결한 한글로 작성)

| 접두사 | 용도 | 예시 |
| :--- | :--- | :--- |
| `post:` | 새 포스트 작성, 시리즈 발행, 초안 발행 승격 | `post: CS 기본 소양 시리즈 10편(Web-Network·JVM) 추가` |
| `edit:` | 기존 포스트 내용 수정·최신화, 오탈자·태그·분류 정비 | `edit: 전체 포스트 태그를 영문 소문자 표준 102개로 통합` |
| `feat:` | 블로그 신규 기능, 커스텀 플러그인, SEO·애드센스 확장 | `feat: 관련 글 영역 제목 로케일 오버라이드 훅 추가` |
| `fix:` | 버그, 렌더링·빌드 경고, Liquid·링크 깨짐 수정 | `fix: 포스트 내 미이스케이프 Liquid 구문 일괄 보정` |
| `style:` | CSS/SCSS 디자인, 타이포그래피, 반응형 레이아웃 조정 | `style: 목차 접힘 현상 SCSS 오버라이드로 해결` |
| `ci:` | GitHub Actions 배포·캐싱, Dev Container 환경 설정 | `ci: 링크 미리보기 OpenGraph 캐싱 추가` |
| `docs:` | `README.md`, `AGENTS.md`, 스킬 문서 등 내부 문서 수정 | `docs: AGENTS.md 커밋 메시지 접두사 규칙 개편` |
| `chore:` | QA 스크립트 정비, 의존성 업데이트, 미사용 이미지·파일 정리 | `chore: QA 윈도우 경로 오탐 수정 및 미사용 이미지 정리` |
