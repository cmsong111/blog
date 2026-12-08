---
title: "Dependabot과 Renovate의 모노레포 그룹화와 공급망 쿨다운 비교"
description: "GitHub Dependabot과 Mend Renovate의 공급망 쿨다운, 모노레포 그룹화, Regex 커스텀 매니저, Gradle 메이저 업그레이드 차단 동작을 스키마와 로컬 드라이런으로 비교합니다."
date: 2026-12-08 09:00:00 +0900
tags: [github, ci-cd, monorepo, security, automation]
alt_url: /en/posts/dependabot-vs-renovate-monorepo-grouping-cooldown/
mermaid: true
---

> Dependabot이 다중 디렉터리, 다중 생태계 그룹화, 기본 3일 쿨다운까지 갖추면서 "모노레포면 무조건 Renovate"라는 공식은 더 이상 단순하지 않습니다. 다만 비표준 버전 파일 자동화, 조직 단위 프리셋 상속, 그리고 Gradle 플러그인 마커 아티팩트 같은 세부 제어에서는 두 도구의 설계 차이가 여전히 뚜렷합니다.

> 본문의 Dependabot 설정은 GitHub 공식 문서와 2026-12-09 기준 SchemaStore `dependabot-2.0.json`(`ajv` + `js-yaml`) 검증으로 확인했습니다. 실제 PR 생성, 보안 업데이트 우회, 비-SemVer 생태계 거부는 GitHub 서버 런타임 동작이므로 공식 문서 범위로 구분했습니다. Renovate 결과는 macOS ARM64, Node.js `v22.23.3`, **Renovate CLI `42.99.0`** 환경에서 `renovate-config-validator --strict`와 `renovate --platform=local --dry-run=lookup --repository-cache=reset`을 공개 레지스트리에 직접 조회해 관찰했습니다.
{: .prompt-info }

## 2026년 기준 Dependabot과 Renovate의 기능 변화

예전에는 Dependabot을 선택하면 모노레포에서 패키지마다 PR이 쏟아지고, 릴리스 직후의 악성 패키지를 지연시킬 수단도 없었습니다. 하지만 2026년 하반기 기준 Dependabot은 `.github/dependabot.yml`에서 `directories` 다중 경로와 글롭(`/*`), 단일 생태계 `groups`, 최상위 `multi-ecosystem-groups`를 지원합니다. 특히 **2026년 7월 14일 GitHub Changelog** 이후 모든 지원 생태계의 버전 업데이트에 기본 3일 `cooldown`이 자동 적용되면서 기본 방어선 자체가 높아졌습니다.

그럼에도 모노레포 팀이 두 도구 사이에서 고민하는 지점은 크게 네 가지로 압축됩니다. 공급망 쿨다운과 긴급 보안 패치의 균형, 워크스페이스 자동 탐지와 비표준 파일(`Makefile` 등) 지원, Gradle 같은 빌드 도구의 메이저 업그레이드 함정 방어, 그리고 플랫폼 종속성과 운영 비용입니다.

| 비교 항목 | GitHub Dependabot | Mend Renovate (`42.99.0` 기준) |
| :--- | :--- | :--- |
| 지원 플랫폼 | GitHub 전용 | GitHub, GitLab, Bitbucket, Gitea, Azure DevOps |
| 공급망 쿨다운 | 기본 3일(2026-07-14~), `cooldown`으로 0~90일 설정 | `minimumReleaseAge` + `internalChecksFilter` + `minimumReleaseAgeBehaviour` |
| 보안 패치 우회 | Security Updates는 쿨다운 우회(공식 문서 기준) | `vulnerabilityAlerts.minimumReleaseAge: null` 기본값으로 즉시 PR |
| 모노레포 탐지·그룹화 | `directories`·`groups`·`multi-ecosystem-groups` 명시 | 워크스페이스 자동 탐지 + `packageRules`의 `groupName` |
| 비표준 파일 갱신 | 미지원(지원 생태계만 처리) | `customManagers`(Regex 등)로 `Makefile`·스크립트 갱신 |
| 조직 공통 설정 | 저장소마다 `.github/dependabot.yml` 관리 | `extends`로 원격 조직 프리셋 상속 |
| 자동 머지 | 네이티브 미지원(GitHub Actions 조합 필요) | `automerge` + `platformAutomerge: true` 기본 지원 |
| 실행 인프라 | GitHub 관리형(제로 인프라) | Mend Hosted App 또는 GitHub Action·GitLab `renovate-runner`·셀프 호스팅 |

## 공급망 쿨다운 동작 비교와 보안 패치 우회

계정 탈취로 악성 패키지가 레지스트리에 올라오면 보통 몇 시간에서 며칠 안에 탐지·삭제됩니다. 쿨다운은 새 버전이 배포된 뒤 일정 기간을 기다렸다가 업데이트 PR을 열어 이 초기 노출 창을 피하는 장치입니다.

### Dependabot의 `cooldown`과 스키마 검증의 경계

Dependabot은 `default-days`와 `semver-major-days`, `semver-minor-days`, `semver-patch-days`로 0~90일 범위의 대기 기간을 지정합니다. `0`은 쿨다운 비활성화입니다. 특정 패키지에만 적용하거나 예외를 둘 때는 `include`와 `exclude`를 쓰며(각 최대 150개), 두 목록이 겹치면 `exclude`가 항상 우선합니다. 공식 문서 기준으로 취약점 대응용 Security Updates는 이 쿨다운을 우회해 즉시 열립니다.

모노레포용 `.github/dependabot.yml`과 경계 사례를 SchemaStore `dependabot-2.0.json`으로 검증하면 흥미로운 경계가 드러납니다.

```text
=== dependabot-valid.yml ===
PASS: dependabot-valid.yml
EXIT=0
=== dependabot-zero-cooldown.yml ===
PASS: dependabot-zero-cooldown.yml
EXIT=0
=== dependabot-invalid-cooldown.yml ===
FAIL: dependabot-invalid-cooldown.yml
  - /updates/0/cooldown additionalProperties: must NOT have additional properties ({"additionalProperty":"days"})
  - /updates/0/cooldown/default-days maximum: must be <= 90 ({"comparison":"<=","limit":90})
EXIT=1
=== dependabot-invalid-dirs.yml ===
FAIL: dependabot-invalid-dirs.yml
  - /updates/0 oneOf: must match exactly one schema in oneOf ({"passingSchemas":[0,1]})
EXIT=1
=== dependabot-nonsemver-actions.yml ===
PASS: dependabot-nonsemver-actions.yml
EXIT=0
```

`default-days: 91`, 오타 키(`days`), `directory`와 `directories` 동시 지정은 로컬 JSON Schema 단계에서 바로 잡힙니다. 반면 `github-actions` 같은 비-SemVer 생태계에 `semver-major-days: 14`를 넣은 파일(`dependabot-nonsemver-actions.yml`)은 SchemaStore 검증을 `EXIT=0`으로 통과했습니다. GitHub 공식 문서상 `github-actions`, `docker`, `terraform`에는 `semver-*-days`를 쓸 수 없으며 실제 거부는 GitHub 서버 런타임에서 일어납니다. CI에서 JSON Schema만 통과했다고 안심하면 안 되는 이유입니다.

### Renovate의 `minimumReleaseAge` 폴백과 타임스탬프 정책

Renovate는 `minimumReleaseAge`(예: `"7 days"`)로 쿨다운을 설정합니다. Renovate `42.99.0` 내장 옵션 소스를 확인해 보니 `internalChecksFilter`의 기본값이 이미 `"strict"`로 승격되어 있고, `minimumReleaseAgeBehaviour`는 `"timestamp-required"`, `vulnerabilityAlerts.minimumReleaseAge`는 `null`(`prCreation: "immediate"`, `commitMessageSuffix: "[SECURITY]"`)입니다. 즉 전역 쿨다운을 7일로 걸어도 취약점 패치는 우회되고, 일반 업데이트는 쿨다운이 끝나기 전까지 PR 생성이 억제됩니다. 다만 조직 프리셋이 값을 덮어쓸 수 있으므로 `renovate.json`에 `"internalChecksFilter": "strict"`를 명시해 두는 편이 안전합니다.

2026-12-08 기준 공개 npm 패키지 `axios`(`1.22.0`은 릴리스 후 5일 경과, `1.21.1`은 28일 경과)와 타임스탬프가 없는 Docker Hub 이미지 `eclipse-temurin`으로 로컬 드라이런을 돌려보면 세 가지 동작이 분명하게 갈립니다.

1. **자동 폴백**: `axios`가 `1.7.0`일 때 쿨다운이 없으면 `1.22.0`을 제안하지만, `minimumReleaseAge: "7 days"`를 적용하면 7일을 넘긴 직전 안정 버전 **`1.21.1`**로 자동 폴백합니다.
2. **단독 최신 후보의 보류**: `axios`가 이미 `1.21.1`이라 `1.22.0`만 후보일 때 `internalChecksFilter: "strict"`는 `"pendingChecks": true`를 붙여 PR 생성을 막고, `"none"`은 해당 플래그를 제거합니다.
3. **타임스탬프 부재 처리**: Docker Hub의 `eclipse-temurin`처럼 레지스트리가 `releaseTimestamp`를 주지 않으면 기본값인 `timestamp-required`에서는 `pendingChecks: true`로 보류되고, `timestamp-optional`로 바꿔야 통과합니다.

```json
// minimumReleaseAge: "7 days", internalChecksFilter: "strict", minimumReleaseAgeBehaviour: "timestamp-required"
{
  "depName": "axios",
  "newValue": "1.22.0",
  "releaseTimestamp": "2026-12-02T19:09:08.591Z",
  "newVersionAgeInDays": 5,
  "pendingChecks": true
}
{
  "depName": "eclipse-temurin",
  "newValue": "21.0.13_9-jre-alpine",
  "pendingChecks": true
}
```

```mermaid
flowchart TD
    A["새 버전 후보 탐지"] --> B{"취약점 보안 패치인가"}
    B -->|"예"| C["쿨다운 우회 및 즉시 PR"]
    B -->|"아니오"| D{"쿨다운·타임스탬프 충족 여부"}
    D -->|"7일 미만 또는 타임스탬프 없음"| E["pendingChecks 보류"]
    D -->|"7일 경과 또는 이전 버전 폴백"| F["정상 PR 생성 대상"]
```

> 봇 레벨 쿨다운은 PR 생성 시점만 통제합니다. 개발자가 로컬에서 `npm install`로 새 패키지를 직접 추가하는 경로까지 막으려면 `npm`의 `min-release-age`, `pnpm`의 `minimumReleaseAge`, 그리고 `ignore-scripts` 같은 패키지 매니저 설정을 함께 두어야 합니다.
{: .prompt-tip }

## 모노레포 그룹화와 비표준 파일 자동화

프론트엔드(`frontend/package.json`), 백엔드(`backend/gradle/libs.versions.toml`), `Dockerfile`, `Makefile`이 한 저장소에 섞여 있는 모노레포를 기준으로 두 설정을 나란히 비교해 보겠습니다.

### Dependabot `.github/dependabot.yml`

Dependabot은 생태계와 경로를 명시적으로 선언합니다. `directories`로 여러 경로를 묶고, `docker`와 `github-actions`는 최상위 `multi-ecosystem-groups`로 주간 배치 PR 하나로 합칠 수 있습니다.

```yaml
# .github/dependabot.yml
version: 2

multi-ecosystem-groups:
  weekly-platform:
    schedule:
      interval: "weekly"
      day: "monday"
      time: "09:00"
      timezone: "Asia/Seoul"
    labels:
      - "dependencies"
      - "weekly-batch"

updates:
  - package-ecosystem: "npm"
    directories:
      - "/frontend"
      - "/packages/*"
    schedule:
      interval: "weekly"
      day: "monday"
      time: "09:00"
      timezone: "Asia/Seoul"
    cooldown:
      default-days: 7
      semver-major-days: 14
      semver-minor-days: 7
      semver-patch-days: 3
      exclude:
        - "@my-org/*"
    groups:
      npm-minor-patch:
        applies-to: "version-updates"
        update-types:
          - "minor"
          - "patch"
    open-pull-requests-limit: 5

  - package-ecosystem: "gradle"
    directory: "/backend"
    schedule:
      interval: "weekly"
      day: "monday"
      time: "09:00"
      timezone: "Asia/Seoul"
    cooldown:
      default-days: 7
      semver-major-days: 14
    groups:
      spring-ecosystem:
        applies-to: "version-updates"
        patterns:
          - "org.springframework*"
    ignore:
      - dependency-name: "org.cyclonedx.bom"
        update-types:
          - "version-update:semver-major"
    open-pull-requests-limit: 5

  - package-ecosystem: "docker"
    directory: "/"
    multi-ecosystem-group: "weekly-platform"
    cooldown:
      default-days: 7

  - package-ecosystem: "github-actions"
    directory: "/"
    multi-ecosystem-group: "weekly-platform"
    cooldown:
      default-days: 7
```

### Renovate `renovate.json`과 `Makefile` Regex 매니저

Renovate는 경로를 일일이 적지 않아도 워크스페이스를 스캔합니다. `extends`에 `"github>org/repo:preset"` 같은 조직 공통 프리셋을 넣으면 수십 개 저장소가 같은 쿨다운·그룹화 정책을 상속할 수 있고, `config:recommended`에 포함된 `dependencyDashboard`가 보류된 업데이트를 단일 GitHub 이슈로 모아 줍니다.

```json
// renovate.json
{
  "$schema": "https://docs.renovatebot.com/renovate-schema.json",
  "extends": [
    "config:recommended"
  ],
  "minimumReleaseAge": "7 days",
  "minimumReleaseAgeBehaviour": "timestamp-optional",
  "internalChecksFilter": "strict",
  "packageRules": [
    {
      "matchManagers": ["npm"],
      "matchUpdateTypes": ["minor", "patch"],
      "groupName": "npm non-major"
    },
    {
      "matchManagers": ["gradle"],
      "matchPackageNames": ["/^org\\.springframework/"],
      "groupName": "spring ecosystem"
    }
  ],
  "customManagers": [
    {
      "customType": "regex",
      "managerFilePatterns": ["/(^|/)Makefile$/"],
      "matchStrings": [
        "TRIVY_VERSION\\s*:=\\s*(?<currentValue>[\\d.]+)"
      ],
      "depNameTemplate": "aquasec/trivy",
      "datasourceTemplate": "docker"
    }
  ]
}
```

설정을 적용하기 전에 `renovate-config-validator --strict`를 돌리면 구형 문법을 즉시 잡아낼 수 있습니다. `config:base`, `stabilityDays`, `regexManagers` + `fileMatch`를 넣은 구형 설정은 `EXIT=1`과 함께 최신 키(`config:recommended`, `minimumReleaseAge`, `customManagers` + `managerFilePatterns`)로 변환한 `newConfig`를 출력합니다.

```bash
npx --yes --package renovate -- renovate-config-validator --strict renovate.json
```

```text
INFO: Validating renovate.json as global config
INFO: Config validated successfully
```

이제 `TRIVY_VERSION := 0.58.0`이 들어 있는 `Makefile`을 포함한 모노레포에서 로컬 드라이런을 실행해 보았습니다. 로컬 모드(`--platform=local`)에서는 `renovate.json`이 Git에 커밋되어 있어야 저장소 설정으로 로드됩니다.

```bash
LOG_LEVEL=debug LOG_FORMAT=json npx --yes renovate \
  --platform=local --dry-run=lookup --repository-cache=reset
```

```text
- dockerfile (Dockerfile):
    eclipse-temurin 21.0.5_11-jre-alpine -> 21.0.13_9-jre-alpine (patch), 25.0.5_8-jre-alpine (major)
- gradle (backend/gradle/libs.versions.toml):
    spring-boot-starter-web (currentValue: null) -> updates: []
    jackson-databind        (currentValue: null) -> updates: []
    org.springframework.boot 3.5.0 -> 3.5.16 (branch: renovate/spring-ecosystem), 4.2.0 (branch: renovate/major-spring-ecosystem)
    org.cyclonedx.bom        2.4.1 -> 3.6.1  (branch: renovate/major-cyclonedx.bom)
- npm (frontend/package.json):
    axios       1.7.0  -> 1.21.1  (branch: renovate/npm-non-major)
    lodash      4.17.20 -> 4.18.1 (branch: renovate/npm-non-major)
    @types/node 22.10.0 -> 22.20.7 (branch: renovate/npm-non-major), 26.6.11 (branch: renovate/node-26.x)
- regex (Makefile):
    aquasec/trivy 0.58.0 -> 0.77.0 (datasource: docker, branch: renovate/aquasec-trivy-0.x)
```

경로를 하나도 지정하지 않았는데 4개 매니저가 모두 탐지되었습니다. `npm`의 minor/patch 3건은 `renovate/npm-non-major` 단일 브랜치로 묶이고 `@types/node` 메이저(`26.6.11`)만 별도 브랜치로 분리되었습니다. Dependabot에서는 손대기 어려운 `Makefile` 안의 `TRIVY_VERSION`도 `customManagers` Regex로 추출해 `0.77.0`까지 조회했습니다.

## Spring Boot와 Gradle 메이저 업그레이드 차단 함정

자동화 봇이 가장 위험해지는 순간은 "빌드는 통과하는데 런타임이나 산출물이 조용히 깨지는" 메이저 업그레이드입니다. 이전 글([Spring Boot Gradle 플러그인의 AOT·BuildInfo·SBOM 연동 원리](/posts/spring-boot-gradle-plugin-aot-buildinfo-sbom/))에서 확인했듯, Spring Boot 3.5.x 환경에서 `org.cyclonedx.bom` 플러그인을 2.x에서 3.x로 올리면 빌드 경고 없이 `bootJar` 안의 SBOM만 누락됩니다.

먼저 `backend/gradle/libs.versions.toml`에서 Spring Boot BOM에 버전을 위임한 `spring-boot-starter-web`과 `jackson-databind`를 살펴보면, 위 드라이런 출력처럼 `currentValue: null`, `updates: []`로 잡혀 직접 갱신 대상에서 빠집니다. BOM을 따라가므로 의도한 대로 동작합니다.

문제는 `[plugins]`에 선언한 `org.cyclonedx.bom = "2.4.1"`입니다. 차단 규칙을 넣지 않으면 Renovate가 `3.6.1` 메이저 업데이트를 올립니다. 이때 흔히 하는 실수가 `matchPackageNames`에 플러그인 ID인 `"org.cyclonedx.bom"`만 적는 것입니다. 직접 실행해 보면 **규칙이 아예 매칭되지 않아 `3.6.1` 후보가 그대로 남습니다.**

```json
// matchPackageNames: ["org.cyclonedx.bom"] -> 무음 실패 (3.6.1 후보가 그대로 남음)
{
  "depName": "org.cyclonedx.bom",
  "packageName": "org.cyclonedx.bom:org.cyclonedx.bom.gradle.plugin",
  "currentValue": "2.4.1",
  "updates": [
    { "newValue": "3.6.1", "updateType": "major", "branchName": "renovate/major-cyclonedx.bom" }
  ]
}
```

Renovate의 Gradle 매니저는 플러그인을 해석할 때 `depName`은 `"org.cyclonedx.bom"`으로 두지만 실제 `packageName`은 Gradle Plugin Portal 마커 아티팩트 좌표인 **`org.cyclonedx.bom:org.cyclonedx.bom.gradle.plugin`**으로 기록합니다. `matchPackageNames`를 이 마커 아티팩트 이름으로 고치고 `"allowedVersions": "<3.0.0"`을 적용해 다시 실행하자 비로소 `3.6.1`이 차단되었습니다.

```json
// matchPackageNames: ["org.cyclonedx.bom:org.cyclonedx.bom.gradle.plugin"] + allowedVersions: "<3.0.0"
{
  "depName": "org.cyclonedx.bom",
  "packageName": "org.cyclonedx.bom:org.cyclonedx.bom.gradle.plugin",
  "currentValue": "2.4.1",
  "updates": []
}
```

Dependabot에서는 앞서 `.github/dependabot.yml`에 적은 것처럼 `ignore` 블록에 `dependency-name: "org.cyclonedx.bom"`과 `update-types: ["version-update:semver-major"]`를 지정합니다. 도구마다 플러그인 이름을 매칭하는 기준이 다르므로, 차단 규칙을 넣은 뒤에는 반드시 드라이런 로그나 첫 실행 결과로 실제 차단 여부를 확인해야 합니다.

## 자동 머지와 셀프 호스팅 운영 비용

기능표만 보면 Renovate가 모든 면에서 우세해 보이지만, 운영 관점에서는 비용이 분명히 존재합니다.

- **자동 머지**: Renovate `42.99.0`은 `platformAutomerge: true`가 기본값이라 `automerge: true`만 켜면 GitHub/GitLab의 브랜치 보호 규칙과 머지 큐를 그대로 따르며 자동 머지합니다. Dependabot은 네이티브 자동 머지가 없어 `dependabot/fetch-metadata` 액션 기반의 GitHub Actions 워크플로를 따로 유지해야 합니다.
- **실행 인프라와 `GITHUB_COM_TOKEN`**: Dependabot은 GitHub 저장소에서 설정 파일만 커밋하면 별도 러너나 토큰 없이 돌아갑니다. 프라이빗 레지스트리도 `registries` 블록과 GitHub Secrets로 연결됩니다. 반면 Renovate를 GitHub Action, GitLab `renovate-runner`, 혹은 셀프 호스팅 CE/EE로 돌리면 스케줄러, 캐시, 그리고 러너 격리 보안(패키지 매니저 설치 스크립트 실행 위험 차단)을 팀이 직접 관리해야 합니다.
- **무토큰 조회 제약**: 실제로 `Makefile` Regex 매니저의 `datasourceTemplate`을 `"github-releases"`로 두고 `GITHUB_COM_TOKEN` 없이 실행하자 아래 경고와 함께 업데이트 조회가 생략되었습니다. GitLab 셀프 호스팅 환경이라도 릴리스 노트와 GitHub Releases 메타데이터를 안정적으로 읽으려면 읽기 전용 `GITHUB_COM_TOKEN` 발급과 교체가 사실상 필수입니다.

```json
{"level":40,"msg":"GitHub token is required for some dependencies"}
```

> 주의: Dependabot에서 Renovate로 전환할 때 같은 생태계에 두 봇을 동시에 켜 두면 서로 lockfile을 덮어쓰며 경쟁 PR과 무한 리베이스가 발생합니다. 먼저 `.github/dependabot.yml`의 버전 업데이트를 끄고(필요 시 보안 알림만 유지), Renovate 온보딩을 진행해야 합니다.
{: .prompt-warning }

## 팀 상황별 선택 기준과 점검 항목

기능이 많다는 이유만으로 Renovate로 옮기면 오히려 운영 부채가 늘어납니다. **다음 조건에 해당하면 Renovate로 옮기지 않고 Dependabot에 머무는 편이 낫습니다.** GitHub만 사용하고, 지원되는 표준 패키지 매니저(npm·Gradle·Docker·GitHub Actions 등)만 쓰며, 저장소 수가 적어 `.github/dependabot.yml` 관리가 부담되지 않고, 별도 토큰·러너·CI 파이프라인을 유지할 여력이 없는 팀이라면 Dependabot의 기본 3일 쿨다운과 `groups`만으로 충분합니다.

반대로 아래 기준에 두 가지 이상 해당하면 Renovate 도입이 운영 비용을 상쇄합니다.

| 판단 기준 | Dependabot 잔류 | Renovate 전환 |
| :--- | :--- | :--- |
| 플랫폼 구성 | GitHub 단일 플랫폼 | GitLab·Bitbucket·Gitea 등 멀티 플랫폼 또는 셀프 호스팅 |
| 저장소·모노레포 규모 | 소수 저장소, 경로 고정 | 수십 개 저장소(`extends` 프리셋 필요) 또는 동적 모노레포 |
| 비표준 버전 파일 | 없음 | `Makefile`, 커스텀 `Dockerfile`, CI 스크립트 버전 관리 필요 |
| 쿨다운·자동 머지 요구 | 기본 3~90일 쿨다운, 수동 머지 중심 | 타임스탬프 누락 정책 세분화, 네이티브 `platformAutomerge` |

실무에 적용하기 전에는 다음 네 가지를 순서대로 점검해 보시기 바랍니다.

1. **쿨다운과 보안 우회 확인**: Dependabot은 비-SemVer 생태계(`docker`, `github-actions`)에 `semver-*-days`를 넣지 않았는지 확인하고, Renovate는 Docker 이미지처럼 타임스탬프가 없는 의존성에 `timestamp-optional`이 필요한지 결정합니다.
2. **차단 규칙 실증**: Gradle 플러그인처럼 마커 아티팩트 좌표가 다른 대상은 `renovate --platform=local --dry-run=lookup`으로 실제 `updates: []`가 나오는지 확인합니다.
3. **설정 검증 자동화**: CI에 `renovate-config-validator --strict` 또는 SchemaStore 기반 YAML 검증을 붙여 오타와 구형 옵션을 PR 단계에서 차단합니다.
4. **중복 실행 방지**: 전환 시 Dependabot 버전 업데이트를 먼저 비활성화하고, 셀프 호스팅 Renovate라면 읽기 전용 `GITHUB_COM_TOKEN`과 격리된 러너를 준비합니다.

## 참고 자료

{% linkpreview "https://docs.github.com/en/code-security/dependabot/working-with-dependabot/dependabot-options-reference" %}

{% linkpreview "https://docs.renovatebot.com/configuration-options/" %}

{% linkpreview "https://docs.renovatebot.com/modules/manager/regex/" %}
