---
name: blog-writing
description: >-
  남주의 커밋로그(namju.kim) 한국어·영어(`/en/`) 기술 블로그 포스트를 작성·번역(Transcreation)·수정·최신화·검수·정기 점검할 때 사용하는 표준 운영 스킬.
  한/영 작성자 페르소나, 톤앤매너, Anti-AI-Slop 규칙, SEO·다국어(`alt_url`/`hreflang`)·애드센스 연계 구조,
  Front Matter·카테고리 규격, 예제 코드 실행 검증, Mermaid 문법, 이미지 내재화·보안 규칙, 시리즈 병렬 집필, 한·영 원고 독립 검수 및 자동 QA 스크립트(scripts/qa_check.py)를 포함합니다.
---

# 남주의 커밋로그 운영 및 글쓰기 스킬 (`blog-writing`)

블로그 포스트 작성·번역·수정·최신화·검수·정기 점검 시 반드시 아래 참조 문서를 확인하고, 작업 종료 전 내장 QA 스크립트(`scripts/qa_check.py`)를 실행해 오류 0건을 검증합니다.

- **한국어 톤앤매너·템플릿 3종·심화 집필 체크리스트**: [`references/writing-tone.md`](./references/writing-tone.md)
- **영어 톤앤매너·KO→EN 트랜스크리에이션·Anti-AI-Slop 가이드**: [`references/writing-tone-en.md`](./references/writing-tone-en.md)
- **표준 태그 사전 (103개 SSOT, 한/영 공용)**: [`references/tag-taxonomy.md`](./references/tag-taxonomy.md)
- **블로그 운영·애드센스·정기 유지보수 플레이북**: [`references/operations-guide.md`](./references/operations-guide.md)
- **자동 QA 검증 스크립트 (KO + EN 통합)**: [`scripts/qa_check.py`](./scripts/qa_check.py)
- **터미널 실행 결과 캡처 생성기**: [`scripts/render_terminal.py`](./scripts/render_terminal.py)
- **웹 캡처 부분 파싱·강조·마스킹 후처리기**: [`scripts/annotate_screenshot.py`](./scripts/annotate_screenshot.py)

---

## 1. 작업 유형별 표준 워크플로우

### A. 신규 포스트 작성 (단편)
1. **톤앤매너 장착**: [`references/writing-tone.md`](./references/writing-tone.md)를 읽고 경어체(`~합니다/~습니다`), 담백한 제목 원칙, 3대 템플릿(트러블슈팅 / 튜토리얼 / 개념·아키텍처 심화) 확인
2. **공식 문서 팩트체크**: 추측 작성 금지. 최신 공식 문서·릴리즈 노트 기준으로 버전과 아티팩트명·설정 키를 검증
   - 코드·설정·명령의 동작을 다루는 글은 본문을 쓰기 전에 1.E의 최소 예제를 실행합니다.
3. **경로 · 날짜 · 태그 결정**:
   - `_posts/{대분류}/{중분류}/YYYY-MM-DD-kebab-case-slug.md` (단, 서로 다른 대분류 아래 동일 중분류명 금지)
   - **미래 날짜 금지** (`date <= 오늘`, Jekyll `future: false` 기본값)
   - **퍼머링크 슬러그 중복 금지** (전역 퍼머링크가 `/posts/:title/`이므로 파일명의 `slug`는 저장소 전체에서 유일해야 함)
   - **태그**: [`references/tag-taxonomy.md`](./references/tag-taxonomy.md)의 표준 103개 소문자 kebab-case 태그에서 3~5개 우선 선택
4. **구조 설계 (`<h2>` 4~7개 권장)**:
   - 본문 수동 인아티클 광고(`assets/js/adsense-layout.js`)가 직계 `<h2>` 4개 이상일 때 45% 지점, 8개 이상일 때 78% 지점에 자동 삽입되므로 **`<h2>` 섹션을 4~7개로 균형 있게 나누면 목차(TOC)와 광고 배치가 모두 깔끔하게 동작**합니다.
5. **분량 및 품질 기준**:
   - **코드 블록·Mermaid 제외 순수 본문 1,500 ~ 3,500자 내외** (5분 읽기 분량)
   - 상황별 선택 기준표(Decision Matrix) + "언제 쓰지 말아야 하는가" + 내부 동작 원리(One Layer Deeper) + 운영 함정(Edge Case) + 마무리 체크리스트 포함. 실행을 설명하는 글에는 검증한 핵심 코드나 진단 명령을 포함합니다.
   - 본문 문맥상 기존 블로그 글(`/posts/<slug>/`)과 직결되는 지점이 있다면 **인라인 내부 링크 1~2개**를 자연스럽게 연결 (단, 상·하단 이전/다음 시리즈 네비게이션 블록은 금지)
   - 600자 미만의 메모/링크 1줄 초안은 절대 `_posts/`에 두지 않고 `_drafts/`에 보관 (Thin Content 방지)
6. **QA 실행 및 보고**: `python3 .agents/skills/blog-writing/scripts/qa_check.py` 실행 후 `AGENTS.md` 커밋 컨벤션(`post:` / `edit:` 등 영문 접두사 + 한글 요약)으로 커밋 명령어만 제시 (`git commit`/`push` 금지)

### B. 시리즈 연재 작성 (3편 이상)
1. **스캐폴딩 선행**: 비어 있는 과거/현재 날짜 구간을 확인해 모든 편의 파일명·슬러그·Front Matter를 먼저 생성
2. **독립 완결 원칙 (시리즈 네비게이션 미사용)**: 각 포스트는 단독으로 읽어도 완결되도록 작성하며, **본문 상·하단에 "이전 글 / 다음 글" 시리즈 네비게이션 링크 블록을 넣지 않습니다** (관련 글·카테고리 탐색은 Chirpy 테마 기본 기능에 맡김)
3. **병렬 집필**: 파일 소유권을 겹치지 않게 분할(예: 3편씩)해 작성한 뒤, 전체 시리즈를 대상으로 `qa_check.py`로 문법·분량을 일괄 검증. 각 편에서 코드 동작을 다루면 1.E를 적용합니다.

### C. 기존 포스트 최신화 / 리팩토링
1. **버전·생태계 변화 반영**: 아카이브·지원 종료·Breaking Change가 생긴 글은 원문을 무작정 지우기보다 상단에 `{: .prompt-warning }` 콜아웃으로 변경 이력과 대안(포크/후속 도구)을 명시
2. **후속 버전 글 연결**: v1 → v2처럼 후속 글이 발행되면 기존 글 상단에 `{: .prompt-info }` 콜아웃으로 최신 글 링크 연결
3. 코드나 실행 조건을 변경하면 1.E에 따라 바뀐 동작을 다시 확인합니다.

### D. 영문 포스트 작성 및 한국어 포스트 영문 번역 (Transcreation)
1. **영어 톤앤매너 장착**: [`references/writing-tone-en.md`](./references/writing-tone-en.md)를 먼저 읽고 미국식 영어(`en_US`), 1인칭(`I`)·능동태·자연스러운 축약형, Anti-AI-Slop 금지어 목록, Sentence-case 제목 원칙을 준수
2. **직역 금지 · 트랜스크리에이션(Transcreation)**: 한국어 원문을 단어 단위로 직역하지 않고 영어 독자가 자연스럽게 읽는 SVO 단문 구조로 재작성하되, 버전·내부 원리·수치 근거·운영 함정의 기술 밀도는 그대로 유지
   - 같은 코드와 실행 조건은 검증 결과를 공유합니다. 번역에서 코드 동작이나 실행 조건을 바꾸면 1.E에 따라 다시 확인합니다.
3. **경로 · 카테고리 · 태그 · 슬러그**:
   - 경로: `en/_posts/{대분류}/{중분류}/YYYY-MM-DD-kebab-case-slug.md` (한국어 `_posts/`와 동일한 영문 카테고리 폴더 사용, Front Matter에서 `categories` 생략)
   - 슬러그: `en/_posts/` 내부에서 유일해야 함(한국어 원문과 동일한 영문 슬러그 사용 가능)
   - 태그: [`references/tag-taxonomy.md`](./references/tag-taxonomy.md)의 표준 103개 소문자 `kebab-case` 태그에서 3~5개 선택
4. **번역 쌍(`alt_url`) 상호 연결 & 내부 링크**:
   - 한국어 원문이 있는 번역 쌍은 **양쪽 Front Matter에 도메인 루트 기준 `alt_url`을 상호 기재**:
     - 영문 글: `alt_url: /posts/<ko-slug>/`
     - 한국어 글: `alt_url: /en/posts/<en-slug>/`
   - 영문 단독 글(대응 한국어 글 없음)은 **`alt_url`을 생략**(`hreflang` 미출력, 사이드바 지구본은 자동으로 `/` 연결)
   - 영문 글 내부에서 다른 영문 글을 링크할 때는 `/en/posts/<en-slug>/` 경로를 사용(미번역 한국어 글 링크는 꼭 필요할 때만 `(Korean)` 표기와 함께 `/posts/<ko-slug>/` 사용)
5. **분량 · 현지화 기준**:
   - **코드 블록·Mermaid 제외 순수 영문 본문 800 ~ 1,600 words 권장** (5분 읽기 분량, **300 words 미만**은 Thin Content로 금지하며 `en/_drafts/` 보관)
   - 코드 주석, Mermaid 노드/엣지 라벨, Chart.js 라벨, 이미지 `alt`, 캡션(`_Figure 1. ..._`)을 모두 영어로 현지화하고 `{% linkpreview "URL" %}`도 공식 영문 문서를 우선 연결
   - 로컬 이미지는 한국어 글과 동일하게 `/assets/images/YYYY-MM-DD/<name>.png` 경로를 사용(프로덕션 jsDelivr CDN 자동 적용, 한글 UI가 과도한 스크린샷만 영문판 별도 캡처)
6. **이중 빌드 & 다국어 QA 실행**: `qa_check.py`로 KO+EN 정적 검증 및 `alt_url` 상호 참조를 확인하고, Ruby 환경에서는 섹션 5의 이중 빌드(`rsync` 병합) + `htmlproofer` + `tools/check-multilingual.py`까지 통과 확인

### E. 코드 실행 검증과 정리

1. **최소 예제 작성 및 실행**. 블로그 작업 트리 밖에 전용 임시 디렉터리를 만들고, 글에서 설명하려는 동작을 확인할 만큼만 코드나 설정을 작성해 실행합니다. 테스트, CLI 호출, 브라우저 확인 등 주장에 맞는 방법을 사용합니다.
2. **실행 범위 기록**. 실제로 사용한 런타임·라이브러리 버전과 확인한 입력·출력 또는 오류를 기록합니다. 모의 응답으로 테스트했다면 어디까지 확인했는지 본문에 밝힙니다. 화면 구현이나 외부 서비스 연동을 설명할 때는 섹션 3에 따라 실행 증거를 확보합니다. 실행이 막히면 해당 코드의 게재를 보류하고, 막힌 부분을 작업 결과에 명시합니다.
3. **본문에는 핵심 코드만 포함**. 실행으로 확인한 구현·설정·명령에서 동작을 설명하는 부분만 코드 블록으로 옮깁니다. 독자가 적용할 위치와 필요한 전제 조건은 주변 문장에 적습니다. 한·영 글에는 같은 동작과 검증 결과를 담습니다.
4. **검증이 끝나면 실습 파일 제거**. 필요한 결과와 스크린샷을 확보한 뒤, 실습용으로 만든 소스와 테스트, 매니페스트·락파일, 설치 의존성, 빌드 산출물을 포함해 전용 임시 디렉터리를 삭제합니다. 실습 프로젝트나 전체 소스는 블로그 저장소에 커밋하지 않습니다. 최종 `git status --short --untracked-files=all`에서 이번 실습으로 생긴 파일이 작업 트리나 스테이징에 남지 않았는지 확인합니다.

### F. 한·영 원고 독립 검수

1. **서브에이전트가 먼저 읽기.** 한·영 원고를 검수할 때는 이전 대화 맥락을 상속하지 않는 새 서브에이전트에게 읽기 전용 검수를 맡깁니다(Codex의 경우 `fork_turns: "none"`). 검수 요청 범위, 한·영 파일 경로, 문체 가이드, 필요한 실행 기록과 이미지 위치만 전달합니다. 집필 과정의 판단이나 예상 수정안은 첫 검수가 끝날 때까지 공유하지 않습니다. 글이 많으면 번역 쌍을 함께 묶어 나눕니다.
2. **검수 항목과 피드백.** 서브에이전트는 두 언어의 원고와 근거를 대조합니다. 피드백에는 대상 파일과 줄, 확인한 근거, 독자에게 생길 혼동, 필요한 수정 제안을 적습니다.
   - **제목**은 각 언어에서 자연스럽고 본문에서 확인한 동작과 검증 범위를 정확히 드러내는지 봅니다.
   - **실제 요청과 모의 테스트**는 실제로 요청한 대상과 고정 응답을 쓴 구간을 구분합니다. 로컬 모델의 실제 추론, 공개 목록 조회, 모의 응답이 각기 어떤 주장을 뒷받침하는지 한·영 본문에서 확인합니다.
   - **캡처**는 이미지 파일을 직접 열어 화면에 보이는 값·상태와 본문 설명, 캡션, 대체 텍스트를 대조합니다. 이미지를 열 수 없으면 그 확인이 남았음을 피드백에 적습니다.
   - **관련 글 링크**는 대상 글과 섹션이 존재하는지, 본문 언어에 맞는지, 앞뒤 문장에서 연결한 주제를 대상 글이 실제로 다루는지 확인합니다.
3. **메인에이전트가 근거를 보고 수정.** 독립 피드백을 받은 뒤 원고, 실행 기록, 이미지와 링크 대상을 대조해 근거가 있는 수정만 반영합니다. 검증 범위가 불명확하면 원고의 표현을 확인 가능한 범위로 좁힙니다. 필요한 경우 서브에이전트에게 수정분을 다시 확인받고 섹션 5의 QA를 실행합니다. 서브에이전트를 사용할 수 없는 환경에서는 독립 검수 미실행과 수행한 QA를 보고합니다.

---

## 2. Front Matter · SEO · 카테고리 규격

- `_plugins/category-folder-hook.rb`가 폴더 경로로 `categories`를 자동 주입하므로 **한국어(`_posts/`)·영어(`en/_posts/`) 모두 Front Matter에서 `categories`는 생략하고 `tags`만 작성**합니다.
- **표준 카테고리 폴더**:
  - `AI > Concept`: `_posts/AI/Concept/` (영문: `en/_posts/AI/Concept/`)
  - `Blog > Jekyll`: `_posts/Blog/Jekyll/`
  - `Book > DDD`: `_posts/Book/DDD/`
  - `CS > Database / JVM / Web-Network`: `_posts/CS/{중분류}/`
  - `Dev`: `_posts/Dev/`
  - `Docker > Compose / Container / Image / Network`: `_posts/Docker/{중분류}/`
  - `Home Server > Containers`: `_posts/Home Server/Containers/`
  - `Java > Standard`: `_posts/Java/Standard/`
  - `Java > Swing`: `_posts/Java/Swing/`
  - `Kotlin > Practice`: `_posts/Kotlin/Practice/`
  - `Spring > Feature`: `_posts/Spring/Feature/`
  - `Spring > JPA`: `_posts/Spring/JPA/`
  - `Spring > Observability`: `_posts/Spring/Observability/`
  - `Spring > Redis`: `_posts/Spring/Redis/`
  - `Spring > Spring-AI`: `_posts/Spring/Spring-AI/`
  - `Spring > Testing`: `_posts/Spring/Testing/`
  - `Spring > Wanted-Challenge`: `_posts/Spring/Wanted-Challenge/`
  - `Vite`: `_posts/Vite/`

```yaml
---
title: "핵심 기술 키워드와 적용 대상·목적이 명확한 담백한 제목 (KO 30~55자 / EN Sentence case 40~65자)"
description: "검색엔진·SNS 카드용 핵심 요약 1~2문장 (KO 80~155자 / EN 100~160자 권장, 절대 누락 금지)"
date: YYYY-MM-DD HH:MM:SS +0900
tags: [spring-boot, kotlin, jpa, redis] # 100% 영문 소문자 kebab-case, 글당 3~5개 (동의어·약어 중복 금지, 기존 표준 태그 우선 재사용)
alt_url: /en/posts/example-slug/ # 번역 쌍이 존재할 때만 양쪽에 도메인 루트 경로로 상호 선언 (EN 글은 /posts/<ko-slug>/, 단독 글은 생략)
mermaid: true # 본문에 mermaid 코드 블록이 있을 때만 선언 (없으면 생략)
chart: true # 본문에 {: .chart-js } Chart.js 블록이 있을 때만 선언 (없으면 생략)
image:
  path: /assets/images/YYYY-MM-DD/thumbnail.png # 로컬 저장 시 프로덕션 jsDelivr CDN 자동 적용
  alt: 대표 썸네일 설명
---
```

> **제목 금지어**: 의문형(`~할 때?`, `~죽는 이유`, `Why Does ...?`), 과장·어그로 표현(`완벽 해결`, `완전 정복`, `초고속`, `원클릭`, `~의 모든 것`, `치명적 위험`, `Ultimate Guide`, `Everything You Need to Know`, `Mastering`, `Blazing Fast`, `One-Click`), 그리고 불필요한 콜론(`:`) 부제 나열을 피하고 한 문장으로 간결하게 작성합니다.

---

## 3. 시각 자료 · 캡처 · JS 차트 · 보안 규칙

1. **로컬 내재화 우선 (외부 핫링크 금지)**: `velog.velcdn.com` 등 외부 호스팅 이미지에 의존하지 말고 `assets/images/YYYY-MM-DD/`에 저장해 `/assets/images/...` 경로로 참조합니다(이중 슬래시 `/assets//` 주의). 프로덕션 배포 시 `_config_prod.yml`의 jsDelivr CDN이 자동 적용됩니다.
2. **해상도 · 용량 · 캡션 기준**:
   - Chirpy 본문 폭(2x 레티나) 기준 **가로 1,200~1,600px**, WebP 또는 최적화 PNG **100~300KB**(단일 파일 **1MB 이하** 필수) 권장
   - 모든 본문 이미지에는 구체적 `alt`를 작성하고, 바로 아래 한 줄 캡션(한국어 `_그림 1. ..._` / 영어 `_Figure 1. ..._`)을 붙여 스캐닝 가독성을 높입니다.
3. **시각 자료 유형별 의사결정 표 (무엇을 캡처하고 어떻게 만들 것인가)**:

| 유형 | 적합한 장면 | 표준 제작 도구 | 금지 사항 |
| :--- | :--- | :--- | :--- |
| **실제 웹 캡처** | 직접 실행한 웹 UI의 결과·상태 변화, 외부 서비스의 요청 로그·대시보드, 콘솔 설정 위치 | 브라우저 캡처 + 필요 시 `scripts/annotate_screenshot.py` | 여백 많은 전체 화면, 코드·YAML 스크린샷 |
| **터미널 PNG** | 테스트 통과, `curl` 응답, `ss`/`jcmd`/`EXPLAIN` 실제 출력 증거 | `scripts/render_terminal.py` (Tokyo Night 다크 테마, Win/Mac/Linux 폰트 대응) | 30줄 이상 긴 로그 통째로 이미지화(핵심 5~12줄만) |
| **JS 수치 차트** | 벤치마크·전후 수치 비교(p99 지연시간, 번들 크기, 메모리 사용량) | 단순 1시리즈: 내장 `mermaid@11` `xychart-beta` / 다중 시리즈·인터랙티브: `chart: true` + `{: .chart-js }` | 의미 없는 AI 감성 배너·스톡 이미지 남발 |
| **구조 다이어그램** | 요청 흐름·상태 전이·아키텍처 | 4~6노드 세로 흐름: Mermaid `flowchart TD` / 넓은 메모리 맵·계층: 고정 비율 SVG/PNG | 모바일에서 글자가 뭉개지는 대형 `flowchart LR` |

4. **실행 결과와 외부 서비스 기록 캡처**
   - **화면 구현 결과**. UI 코드가 글의 주제라면 예제를 실제로 띄우고 브라우저에서 핵심 결과 화면을 캡처합니다. 스트리밍, 오류 처리처럼 변화 자체가 중요하면 그 차이를 읽을 수 있는 화면을 함께 남깁니다. 글에서 다루는 뷰포트에서 로딩과 주요 동작을 확인하고, 필요한 컴포넌트나 화면 영역을 중심으로 자릅니다.
   - **외부 서비스에서 확인할 수 있는 결과**. 접근 권한이 있는 외부 사이트의 화면이 글의 동작을 뒷받침할 때는 해당 실습의 기록을 확보합니다. 예를 들어 OpenRouter 콘솔에서 이번 요청의 모델과 처리 상태가 보이는 로그를, API 예제에서는 이번 호출의 상태 코드와 핵심 응답을 남깁니다. 글의 주장과 연결되는 필드만 보여줍니다. 응답을 복사해 확인할 필요가 있으면 핵심 필드는 본문 코드 블록으로도 제공합니다.
   - **실행 범위가 드러나는 캡션**. 화면에서 무엇을 확인할 수 있는지 적습니다. 실제 서비스 호출 화면과 로컬 모의 응답을 렌더링한 화면은 각각 어떤 환경에서 얻었는지 명시합니다. 필요한 화면에 접근할 수 없다면 확인한 실행 출력의 범위를 본문이나 작업 결과에 적습니다.
   - **크롭과 후처리**. 원본은 실습 임시 디렉터리에 두고, `scripts/annotate_screenshot.py`로 크롭(`--crop` / `--crop-pct` / `--auto-trim`)하거나 클릭 위치를 강조(`--box`, `--badge`)합니다. 공유할 최종본을 `assets/images/YYYY-MM-DD/<descriptive-name>.webp` 또는 `.png`로 저장합니다.
     ```bash
     python3 .agents/skills/blog-writing/scripts/annotate_screenshot.py \
       --in /path/to/raw-capture.png \
       --out assets/images/YYYY-MM-DD/console-setting.webp \
       --crop-pct 15,10,70,65 \
       --box 420,180,260,48 \
       --badge 405,180,1 \
       --mask 60,40,240,28 \
       --max-width 1400
     ```
   - **게시 직전 이미지 확인**. API 키, 이메일, 계정·워크스페이스 ID, 요청 헤더와 비공개 입력·응답은 필요한 영역만 잘라내거나 불투명 마스킹합니다. 저장된 최종 이미지를 열어 민감정보가 가려졌는지와 핵심 결과가 읽히는지 확인합니다. 실제 실행 로그를 터미널 이미지로 만드는 경우에도 같은 기준을 적용합니다.
5. **터미널 실행 결과 캡처 (`scripts/render_terminal.py`)**:
   - 실제 명령에서 얻은 출력 중 핵심 5~12줄을 발췌합니다. 민감정보를 가린 텍스트를 입력으로 사용하고, 표시 기호가 필요하면 `✓`, `→`, `●`를 사용합니다.
     ```bash
     python3 .agents/skills/blog-writing/scripts/render_terminal.py \
       --title "zsh — ./gradlew test" \
       --out assets/images/YYYY-MM-DD/test-result.png \
       < /path/to/sanitized-output.txt
     ```
6. **문서 내 JS 차트 삽입 규칙 (2가지 방식)**:
   - **방식 A — 내장 Mermaid `xychart-beta` (추가 JS 0바이트, 단순 1시리즈 막대/선 차트 권장)**:
     - Front Matter에 `mermaid: true`만 선언(Chirpy v7.6의 `mermaid@11`이 기본 지원).
     ````markdown
     ```mermaid
     xychart-beta
         title "p99 응답 지연시간 비교 (ms)"
         x-axis ["G1GC", "Generational ZGC"]
         y-axis "Latency (ms)" 0 --> 200
         bar [145, 4]
     ```
     ````
   - **방식 B — 조건부 Chart.js 4 (다중 시리즈·도넛·호버 툴팁 등 인터랙티브 차트)**:
     - Front Matter에 `chart: true`를 선언하면 `_includes/metadata-hook.html`이 해당 글에서만 Chart.js 4와 `assets/js/chart-renderer.js`(다크/라이트 모드 자동 동기화)를 로드합니다.
     - 본문에는 유효한 Chart.js JSON 설정을 ` ```json ` 코드 블록으로 작성하고 직후 줄에 `{: .chart-js }`를 붙입니다:
     ````markdown
     ```json
     {
       "type": "bar",
       "data": {
         "labels": ["HTTP/1.1", "HTTP/2", "HTTP/3"],
         "datasets": [
           { "label": "초기 로딩 (ms)", "data": [820, 460, 310], "backgroundColor": "#7aa2f7" }
         ]
       },
       "options": {
         "plugins": { "title": { "display": true, "text": "프로토콜별 초기 페이지 로딩 비교" } }
       }
     }
     ```
     {: .chart-js }
     ````
7. **외부 참고 링크**: 단순 URL 나열 대신 `{% linkpreview "URL" %}` 태그를 적극 활용합니다.

---

## 4. Mermaid 다이어그램 문법 및 모바일 가독성 수칙

1. **모바일 가독성 우선 (가로 확장 금지)**:
   - 꼭 필요한 아키텍처·흐름 설명에만 사용하고, 단순 비교·목록은 **Markdown 표**로 대체합니다.
   - **세로 방향(`flowchart TD`)을 기본**으로 사용합니다(`flowchart LR`은 노드 2~3개의 초단순 흐름에만 제한적으로 허용).
   - 한 다이어그램에 너무 많은 내용을 담지 않습니다: 핵심 노드 **4~6개 이내**, `sequenceDiagram` 참여자(`participant`) **최대 3~4개 이내**, 노드/화살표 라벨은 **줄당 15자 내외의 짧은 키워드**로 압축합니다.
2. **노드 라벨 특수문자 인용**: 괄호 `()`, 대괄호 `[]`, 중괄호 `{}`, 슬래시 `/`, 콜론 `:`, `&`, `,` 등이 포함되면 반드시 큰따옴표(`A["Docker Engine (/var/run/docker.sock)"]`)로 감쌉니다.
3. **화살표·엣지 라벨**: `flowchart`에서는 `-->`, `-.->`, `==>`만 사용하고, 특수문자·공백이 있는 엣지 라벨은 `-->|"HTTP/WS 프록시"|`처럼 큰따옴표로 감쌉니다.
4. **서브그래프**: 화살표 목적지로 서브그래프 ID 대신 내부 노드 ID를 지정하고, 서브그래프에 직접 `class`를 부여하지 않습니다.
5. **스타일링 HTML 태그 배제**: `<font>`, `<div>`, `<span>`을 사용하지 않습니다(줄바꿈은 `\n` 또는 `<br/>`만 허용).
6. **Front Matter 일치**: 본문에 `mermaid` 블록이 있으면 `mermaid: true`, 없으면 생략해 불필요한 스크립트 로딩을 방지합니다.

---

## 5. 품질 검증 (QA) 절차

보고 전에 아래 QA 스크립트를 실행합니다. 코드 동작을 다룬 글은 1.E의 실행 검증과 파일 정리를 먼저 확인합니다. 한·영 원고 검수는 1.F의 독립 피드백을 반영한 뒤 최종본으로 QA를 실행합니다.

```bash
# 1. 정적 전수 검증 (KO + EN Front Matter, SEO, alt_url 상호 참조, 분량, Mermaid, 이미지, 내부 링크, 보안)
python3 .agents/skills/blog-writing/scripts/qa_check.py

# 2. (Dev Container / Ruby 3.4 환경 사용 시) 한국어 + 영어 이중 빌드, htmlproofer, 다국어 검증
rm -rf /tmp/_site /tmp/_site_en
JEKYLL_ENV=production bundle exec jekyll build -d /tmp/_site --config _config.yml,_config_prod.yml
JEKYLL_ENV=production bundle exec jekyll build -d /tmp/_site_en --config _config.yml,_config_prod.yml,_config_en.yml
rsync -a --exclude='/assets/images/' --exclude='/robots.txt' --exclude='/ads.txt' /tmp/_site_en/ /tmp/_site/en/
bundle exec htmlproofer /tmp/_site \
  --disable-external \
  --ignore-urls "/^http:\/\/127.0.0.1/,/^http:\/\/0.0.0.0/,/^http:\/\/localhost/"
python3 tools/check-multilingual.py /tmp/_site
```

