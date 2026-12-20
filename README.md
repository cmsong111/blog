# 남주의 커밋로그 (Namju's Commit Log)

개발하면서 생각한 것들, 배운 것들, 그리고 트러블슈팅 기록을 남기는 개인 기술 블로그입니다.

- **한국어 사이트**: [https://namju.kim](https://namju.kim)
- **영어 사이트**: [https://namju.kim/en/](https://namju.kim/en/)
- **기술 스택**: Jekyll 4.4 · `jekyll-theme-chirpy` (`~> 7.6`) · Ruby 3.4 · GitHub Pages · VS Code Dev Container

## 저장소 및 설정 구조

### Jekyll 설정 파일 (`_config*.yml`)

| 파일 | 역할 | 주요 설정 |
| :--- | :--- | :--- |
| `_config.yml` | 한국어(`/`) 기본 설정 | `lang: ko`, `timezone: Asia/Seoul`, `baseurl: ""`, `alternate_language_home: /en/`, `pwa.cache.deny_paths: ["/en"]`, `jekyll-linkpreview` |
| `_config_en.yml` | 영어(`/en/`) 오버라이드 설정 | `lang: en`, `locale: en_US`, `baseurl: /en`, `collections_dir: en`, `alternate_language_home: /`, `pwa.enabled: false` |
| `_config_prod.yml` | 프로덕션 이미지 CDN 설정 | `/` 경로 이미지에 jsDelivr CDN 접두사 적용 (로컬 개발 시 미사용) |
| `_config_ci.yml` | CI 빌드 시 동적 생성 (Git 제외) | 배포 커밋 SHA 고정 jsDelivr URL(`@<commit-sha>`)로 이미지 캐시 불변화 |

> `_config_en.yml`은 Jekyll 특성상 `exclude` 배열 전체를 덮어쓰므로, `_config.yml`의 제외 항목을 변경할 때 두 파일을 함께 맞춥니다.

### 주요 디렉토리

```text
.
├── _posts/{대분류}/{중분류}/       # 한국어 포스트 (폴더 경로로 카테고리 자동 주입)
├── en/_posts/{대분류}/{중분류}/    # 영어 포스트 (한국어와 동일한 카테고리 폴더 구조)
├── _drafts/ · en/_drafts/         # 미완성 초안 (프로덕션 빌드 제외)
├── assets/images/YYYY-MM-DD/      # 한·영 공용 포스트 이미지 (프로덕션 시 jsDelivr CDN 적용)
├── _includes/metadata-hook.html   # Chirpy 공식 확장 훅 (hreflang, 네이버 서치어드바이저, AdSense, JSON-LD, Chart.js)
├── _plugins/                      # 카테고리 자동 주입, lastmod, SEO noindex/sitemap, 이미지 크기(CLS 방지), Liquid raw 이스케이프 훅
├── _cache/                        # jekyll-linkpreview OpenGraph 로컬 캐시 (Git 제외)
└── tools/                         # 로컬 실행(run.sh), 빌드·링크 테스트(test.sh), 다국어 검증(check-multilingual.py)
```

## 한국어(`/`) · 영어(`/en/`) 다국어 구성

단일 저장소에서 한국어 사이트(`/`)와 영어 사이트(`/en/`)를 **이중 빌드 후 병합**하는 구조입니다.

- **컬렉션 분리**: 한국어 빌드는 `en/`을 제외하고 `_posts/`·`_tabs/`를 빌드하며, 영어 빌드는 `_config_en.yml`의 `collections_dir: en`으로 `en/_posts/`·`en/_tabs/`를 빌드합니다.
- **번역 쌍 연결 (`alt_url`)**: 한·영 번역 쌍은 양쪽 Front Matter에 도메인 루트 기준 `alt_url`을 상호 기재합니다.
  - 한국어 글: `alt_url: /en/posts/<en-slug>/`
  - 영어 글: `alt_url: /posts/<ko-slug>/`
  - 선언된 `alt_url`은 `<link rel="alternate" hreflang="...">`과 사이드바 언어 전환 버튼에 자동 반영됩니다.
- **PWA 경로 분리**: 한국어 PWA 서비스 워커가 `/en/` 경로를 가로채지 않도록 `_config.yml`의 `pwa.cache.deny_paths`에 `"/en"`을 등록하고, `_config_en.yml`에서는 `pwa.enabled: false`로 설정했습니다.
- **이미지 자산 공유**: 한·영 모두 `/assets/images/YYYY-MM-DD/...` 경로를 공용으로 사용하며, 이중 빌드 병합 시 영어 산출물의 중복 `assets/images/`, `robots.txt`, `ads.txt`는 제외합니다.

## 로컬 미리보기 실행 (`tools/run.sh`)

VS Code Dev Container(`.devcontainer/devcontainer.json`, Ruby 3.4) 또는 로컬 Ruby 3.4 환경에서 `./tools/run.sh`로 개발 서버(`127.0.0.1:4000`)를 실행합니다.

- 기본 실행은 새 글이 홈 목록·페이지네이션에서 빠지지 않도록 **전체 빌드**로 동작하며, 오래된 `.jekyll-metadata`를 자동 정리합니다.
- Dev Container에서는 I/O 속도를 위해 빌드 출력만 컨테이너 내부 `/tmp/_site`(영문은 `/tmp/_site_en`)에 기록합니다.
- `jekyll-linkpreview` 캐시(`_cache/`)는 `-c` 정리 옵션에서도 삭제되지 않으며, 실행 직전에 캐시 적중 현황을 출력합니다.

```bash
# 기본 실행 (한국어 사이트 전체 빌드, _cache/ 유지)
./tools/run.sh

# 빌드 산출물·.jekyll-metadata 초기화 후 재실행 (_cache/ 유지)
./tools/run.sh -c

# 최근 10편만 빠르게 미리보기
./tools/run.sh -n 10

# 단일 포스트 본문 수정 중 빠른 증분 빌드
./tools/run.sh -i

# 초안(_drafts/) 포함 / 영문 사이트(/en/) 미리보기 / 프로덕션 모드
./tools/run.sh -d
./tools/run.sh -e
./tools/run.sh -p

# 전체 옵션 확인
./tools/run.sh --help
```

## 품질 검증 및 이중 빌드 테스트

```bash
# 1. 한·영 정적 QA (Front Matter, alt_url 상호 참조, 분량, Mermaid/Chart.js, 이미지, 보안)
python3 .agents/skills/blog-writing/scripts/qa_check.py

# 2. 한·영 프로덕션 이중 빌드 + htmlproofer 내부 링크/이미지 검증
./tools/test.sh

# 3. 다국어 산출물 검증 (lang, og:locale, canonical, 상호 hreflang, 사이트맵)
python3 tools/check-multilingual.py _site
```

## 배포 및 캐시 관리

`main` 브랜치에 푸시하면 GitHub Actions(`.github/workflows/pages-deploy.yml`)가 아래 순서로 자동 배포합니다.

1. `_config_ci.yml`에 커밋 SHA 고정 jsDelivr CDN URL 생성
2. 한국어(`/`)·영어(`/en/`) 이중 빌드 및 `rsync` 병합
3. `htmlproofer` 내부 링크·이미지 검사 및 `tools/check-multilingual.py` 다국어 검증
4. GitHub Pages 배포

> **Linkpreview OpenGraph 캐시 초기화**: GitHub Actions의 `jekyll-linkpreview` 캐시(`linkpreview-*`)를 수동으로 갱신하려면 저장소의 **Actions → Management → Caches**에서 해당 캐시를 삭제한 뒤 워크플로우를 다시 실행하면 됩니다.

## License

This work is published under the [MIT](LICENSE) License.
