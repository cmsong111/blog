# 블로그 운영 및 유지보수 플레이북 (operations-guide.md)

**남주의 커밋로그([https://namju.kim](https://namju.kim))**를 장기적으로 안정·쾌적하게 운영하기 위한 기술 설정, 수익화(AdSense) 구조, 정기 유지보수 체크리스트를 정리한 문서입니다.

---

## 1. Google AdSense 수동 광고 운영 구조

- **정책**: 자동 광고(Auto Ads)는 포스트 카드 내부 깨짐 및 본문 무작위 삽입을 유발하므로 **OFF**를 유지하고, 아래 **수동 광고 단위 3종**만 사용합니다 (`ca-pub-9883771255224638`).
- **구현 파일**:
  - 로더: `_includes/metadata-hook.html` (`jekyll.environment == 'production'`일 때만 로드)
  - 배치 스크립트: `assets/js/adsense-layout.js` (Chirpy `_layouts/` 덮어쓰기 없음 → 테마 업그레이드 안전)
  - 스타일: `assets/css/jekyll-theme-chirpy.scss`

| 슬롯 이름 | `data-ad-slot` | 포맷 | 노출 위치 및 조건 |
| :--- | :--- | :--- | :--- |
| `namju-sidebar-vertical` | `5274823967` | 디스플레이 수직형 (`vertical`) | **넓은 화면(`>= 1200px`) 전용**. 포스트 페이지에서는 목차(`#toc-wrapper`) 바로 아래, 홈/목록 페이지에서는 `Trending Tags` 아래 `sticky` 고정 |
| `namju-in-article` | `4516149753` | 인아티클 (`fluid`, 데스크톱·모바일 공통) | 포스트 본문(`.content`) 내 직계 `<h2>`가 **2개 이상**이면 **2번째 `<h2>` 직전**에 1개, **7개 이상**이면 **68% 지점 `<h2>` 직전**(`Math.floor(len * 0.68)`)에 1개 추가 (최대 2개) |
| `namju-post-bottom` | `9442007524` | 디스플레이 수평형 (`horizontal`, PC) / 중형 직사각형 `300×250px` (모바일) | 포스트 본문 끝(`.post-tail-wrapper` 직전). 데스크톱(`>= 768px`)은 본문 폭 수평형(`fullWidthResponsive: false`), **모바일(`< 768px`)은 `300×250px` 고정** |

### 글 작성 시 광고·목차 궁합 팁
- 2번째 `<h2>` 직전에 첫 인아티클 광고가 삽입되므로, **1번째 `##` 절은 도입·배경 밀도를 충분히 채워** 글 시작 직후 광고가 뜨는 어색함을 피합니다.
- 일반 글은 직계 `<h2>` **5~6개**(인아티클 광고 1개), 장문·심화 글은 **`<h2>` 7~8개**(인아티클 광고 2개, 예: 7개일 때 2번째·5번째 `##` 직전)로 구성하면 목차(`#toc-wrapper #toc`, `max-height: 42vh`)와 광고 배치가 모두 안정적입니다.
- `###` 하위 제목을 과도하게 쪼개면 우측 TOC가 길어져 스크롤이 생기므로, `##` 중심으로 흐름을 잡고 꼭 필요한 분기에만 `###`를 사용합니다.
- 좁은 화면(`< 1200px`)에서는 사이드바 광고 자체가 DOM에 주입되지 않으므로 `availableWidth=0` 콘솔 에러가 발생하지 않습니다.

---

## 2. 초안(`_drafts/` · `en/_drafts/`) 및 발행(`_posts/` · `en/_posts/`) 라이프사이클

1. **초안 작성 중**: 본문이 기준 미만(한국어 600자 / 영어 300 words 미만)이거나 링크·메모만 있는 글은 `_drafts/{카테고리}/YYYY-MM-DD-slug.md`(영문은 `en/_drafts/{카테고리}/YYYY-MM-DD-slug.md`)에 보관합니다.
2. **발행 승격 조건**:
   - 코드·Mermaid 제외 순수 본문 한국어 3,000자 이상(심화 5,000자+) / 영어 1,200 words 이상(심화 2,000 words+) 권장
   - `title`, `description`, `date`(오늘 이하, 비어 있는 날짜), `tags` 완비 (번역 쌍은 양쪽 `alt_url` 상호 기재)
   - [AGENTS.md](../../../../AGENTS.md#0-기술-글-작업-오케스트레이션)에 따른 근거 검수와 최종 QA. 핵심 근거를 확인할 수 없으면 초안을 유지합니다.
3. **발행 이동**. 요청 범위에 따라 `_posts/{카테고리}/` 또는 `en/_posts/{카테고리}/`로 옮깁니다. 커밋·푸시는 [Git 및 작업 수칙](../../../../AGENTS.md#3-git-및-작업-수칙)을 따릅니다.

---

## 3. 검색 콘솔 · 색인 운영 (Google Search Console & 네이버 서치어드바이저)

블로그에 구현된 기술 SEO 장치와 발행 후 검색 콘솔 점검 루프를 함께 관리합니다.

- **구현된 자동화 장치**:
  - `_includes/metadata-hook.html`: 네이버 서치어드바이저 소유 확인, 한·영 상호 `hreflang`, `BreadcrumbList` JSON-LD, 조건부 `noindex` 주입
  - `_plugins/seo-sitemap-hook.rb`: 얇은 태그 아카이브(`/tags/*/`) 및 페이지네이션(`/page2+/`) `sitemap.xml` 제외 및 `noindex` 자동 적용
  - `_plugins/image-dimensions-hook.rb`: 로컬 이미지 고유 `width`/`height` 자동 주입 (Core Web Vitals CLS 방지)
- **발행 후 점검 루프**:
  - **사이트맵 · 색인 상태**: Google Search Console과 네이버 서치어드바이저에서 `/sitemap.xml` 및 `/en/sitemap.xml` 반영 여부, 색인 제외 사유(`발견됨 - 현재 색인이 생성되지 않음`, `중복 페이지` 등) 확인
  - **다국어 `hreflang` 확인**: 번역 쌍 발행 후 `tools/check-multilingual.py` 통과 여부와 실제 검색 결과에서 언어별 URL이 올바르게 매칭되는지 점검
  - **CTR · 검색어 피드백**: 노출은 높지만 CTR이 낮은 글은 `title`·`description`과 검색 의도의 어긋남을 점검하고, 원래 글과 다른 질문으로 유입되는 검색어는 `blog-tech-research`의 후속 글감 후보로 연결 (`references/discovery-guide.md` 기준)

---

## 4. 정기 유지보수 체크리스트 (월간 / 분기별)

```bash
# 원커맨드 전체 저장소 건강 점검 (KO + EN 통합)
python3 .agents/skills/blog-writing/scripts/qa_check.py
```

1. **검색 콘솔 · 색인 점검 (월간)**:
   - Google Search Console 및 네이버 서치어드바이저에서 신규 발행 글 색인 누락, 크롤링 오류, `noindex` 오적용 여부 확인
   - 노출↑·CTR↓ 상위 글 및 유입이 급감한 글 목록을 추려 `title`/`description` 개선 또는 최신화 대상으로 분류
2. **기술 최신성 점검 (분기별)**:
   - 홈서버 컨테이너(Docker 이미지 아카이브/유지보수 중단 여부), Spring Boot / Spring AI / Vite 메이저 릴리즈 변경점 확인
   - 더 이상 동작하지 않는 글은 상단에 `{: .prompt-warning }`으로 변경 이력과 대안 도구 안내 추가 (번역 쌍이 있는 경우 한국어·영어 글 모두 동기화)
   - 후속 버전(v1 → v2) 글 발행 시 기존 글 상단에 `{: .prompt-info }` 크로스 링크 추가
3. **자산 및 설정 점검**:
   - `assets/images/` 내 미사용(고아) 이미지 및 1MB 초과 이미지 정리
   - `_config.yml` 및 `_config_en.yml` `exclude`, `.github/workflows/pages-deploy.yml` `paths-ignore`에 내부 문서·스킬 폴더가 누락되지 않았는지 확인
4. **인프라·테마 버전 점검 (반기별)**:
   - `jekyll-theme-chirpy`, `jekyll`, `html-proofer`, GitHub Actions, Ruby 버전, `.devcontainer/devcontainer.json` 베이스 이미지 LTS 상태 확인

