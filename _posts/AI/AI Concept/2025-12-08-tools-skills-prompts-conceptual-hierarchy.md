---
title: "AI 에이전트의 Tools, Skills, Prompts 개념적 위계와 설계 구분"
description: "단일 함수 호출에 불과한 Tool의 원자적 한계를 극복하고, 프롬프트 지침·도구 오케스트레이션·도메인 규칙·폴백 로직을 캡슐화한 'Skill'의 개념적 위계와 최신 에이전트 런타임의 표준 스킬 아키텍처를 분석합니다."
date: 2025-12-08 12:00:00 +0900
tags: [ai, ai-agent, agent-skills, tool-calling, prompt-engineering]
alt_url: /en/posts/tools-skills-prompts-conceptual-hierarchy/
mermaid: true
---

> LLM 기반 에이전트를 구축할 때 단순 프롬프트와 개별 함수 호출 도구(Tool)만으로는 복잡한 다단계 엔지니어링 작업을 일관성 있게 완수하기 어렵습니다. 이 글에서는 원자적 I/O를 수행하는 Tool, 인지적 맥락을 부여하는 Prompt, 그리고 절차적 도메인 지식과 오류 복구 체계를 캡슐화한 **스킬(Skill)**의 개념적 위계를 정리하고, 점진적 로딩(Progressive Disclosure) 기반의 표준 스킬 아키텍처와 적용 기준을 다룹니다.

---

## 1. 원자적 도구 호출의 한계와 추상화의 부재

LLM에 [Function Calling](/posts/llm-tool-use-and-function-calling-mechanisms/)이 도입되면서 모델은 파일 읽기·쓰기, 쉘 명령 실행, REST API 호출을 통해 외부 시스템과 상호작용할 수 있게 되었습니다. 그러나 실제 프로덕션 엔지니어링 작업에 에이전트를 연결해 보면 **단일 도구(Tool)의 나열만으로는 재현 가능한 자동화를 달성하기 어렵다**는 한계에 부딪힙니다.

### 1.1 도구의 원자성(Atomicity)과 절차적 지식의 결여

개별 도구는 본질적으로 상태가 없고(Stateless) 원자적(Atomic)입니다. 예를 들어 `run_command` 도구는 쉘 명령 문자열을 받아 표준 출력을 돌려줄 뿐입니다.

- 빌드, 테스트, 태그 발행 파이프라인을 어떤 순서로 실행해야 하는지
- 중간 단계가 실패했을 때 어떤 로그를 확인하고 어떻게 롤백해야 하는지
- 프로덕션 배포 전에 반드시 통과해야 하는 사전 검증(Pre-flight Check)이 무엇인지

이러한 **도메인 절차와 엔지니어링 규칙**은 도구 시그니처(`parameters: { command: string }`) 안에 담을 수 없습니다. 절차적 기준이 없으면 모델은 실행할 때마다 순서를 임의로 추측하거나 검증 단계를 건너뛰게 됩니다.

### 1.2 프롬프트 비대화와 주의 집중력 분산(Attention Dilution)

절차적 지식을 주입하기 위해 흔히 쓰는 우회책은 시스템 프롬프트에 모든 업무 규칙을 한꺼번에 적는 것입니다. 그러나 Git 릴리즈 수칙, DB 마이그레이션 검사, API 보안 감사 규칙을 하나의 시스템 프롬프트에 몰아넣으면 세 가지 문제가 생깁니다.

1. **컨텍스트 낭비와 추론 비용 증가**: 현재 요청과 무관한 업무 지침까지 매 턴 입력 토큰으로 전송됩니다.
2. **주의 집중력 분산(Lost in the Middle)**: 프롬프트가 수만 토큰으로 길어지면 모델이 핵심 금지 사항을 놓치거나 다른 워크플로우의 규칙을 섞어 적용합니다.
3. **재사용과 버전 관리 불가**: 거대한 단일 텍스트 덩어리는 특정 워크플로우만 안전하게 수정하거나 코드 리뷰·팀 공유를 하기 어렵습니다.

이 간극을 메우는 추상화 계층이 바로 **스킬(Skill)**입니다.

---

## 2. Prompt, Tool, Skill의 3단계 개념적 위계

에이전트 런타임을 예측 가능하게 유지하려면 Prompt, Tool, Skill의 책임 경계를 명확히 분리해야 합니다.

```mermaid
flowchart TD
    Goal["사용자 목표 + 경량 시스템 프롬프트"] --> Planner["오케스트레이터 (스킬 색인 매칭)"]
    Planner -->|"온디맨드 로딩"| Skill["SKILL.md (절차·제약·롤백 규칙)"]
    Skill -->|"정밀 연산 위임"| Scripts["scripts/ (결정론적 스크립트)"]
    Skill -->|"필요 시 참조"| Refs["references/ (도메인 정책 문서)"]
    Skill -->|"순차 오케스트레이션"| Tools["Atomic Tools (run_command, read_file, API)"]
```

### 개념별 역할 비교

| 분류 | 추상화 대상 | 핵심 역할 | 예시 |
| :--- | :--- | :--- | :--- |
| **Prompt** | 인지적 상태 (Cognitive State) | 모델의 역할, 페르소나, 출력 형식, 상위 원칙 정의 | *"당신은 백엔드 릴리즈 엔지니어입니다."* |
| **Tool** | 원자적 메커니즘 (Atomic Mechanism) | 외부 환경과 물리적으로 상호작용하는 단일 I/O API | `run_command`, `read_file`, `web_search` |
| **Skill** | 절차적 역량 (Procedural Capability) | 특정 도메인 작업을 위한 **[지침 + 도구 순서 + 도메인 규칙 + 결정론적 스크립트 + 롤백 로직]의 캡슐화** | `git-release-manager`, `db-migration-verifier` |

- **도구(Tool)는 손발**입니다. 단일 동작은 실행하지만 다음 순서를 알지 못합니다.
- **프롬프트(Prompt)는 상위 방향성**을 잡지만, 수십 가지 세부 절차를 모두 떠안으면 통제력을 잃습니다.
- **스킬(Skill)은 패키징된 실행 절차**입니다. 어떤 도구를 어떤 순서로 실행하고, 실패 시 무엇을 검증·롤백해야 하는지 완결된 단위로 정의합니다.

---

## 3. 점진적 로딩(Progressive Disclosure) 아키텍처

스킬 아키텍처의 핵심 메커니즘은 **점진적 로딩(Progressive Disclosure)**입니다. 에이전트가 시작할 때 모든 스킬 본문을 컨텍스트에 올리지 않고, 필요한 시점에 3단계로 나누어 읽습니다.

```mermaid
sequenceDiagram
    autonumber
    participant Agent as 에이전트 런타임
    participant Memory as LLM 컨텍스트
    participant Disk as 스킬 저장소 (.agents/skills/)

    Note over Agent,Disk: 1단계: 검색 (Discovery)
    Disk->>Memory: 스킬 name + 1줄 description만 주입 (~50 토큰/스킬)

    Note over Agent,Disk: 2단계: 발동 (Activation)
    Agent->>Disk: 요청 의도에 맞는 SKILL.md 읽기
    Disk-->>Memory: 작업 절차 및 금지 규칙 로딩

    Note over Agent,Disk: 3단계: 심층 실행 (Deep Execution)
    Agent->>Disk: scripts/ 실행 및 필요 시 references/ 열람
    Disk-->>Memory: stdout 결과 반환 -> 원자적 Tool 완료
```

1. **검색 단계(Discovery)**: 초기 시스템 프롬프트에는 각 스킬의 `name`과 짧은 `description`만 포함합니다. 스킬이 50개 이상 등록되어 있어도 기본 색인은 수천 토큰 이내로 가볍게 유지됩니다.
2. **발동 단계(Activation)**: 사용자의 요청이 특정 스킬의 발동 조건과 일치하면, 에이전트가 파일 읽기 도구로 해당 `SKILL.md` 본문을 컨텍스트에 적재합니다.
3. **심층 실행 단계(Deep Execution)**: 정규식 검사, SemVer 버전 계산, 대량 파일 검증처럼 LLM이 실수하기 쉬운 연산은 `scripts/`의 결정론적 스크립트에 위임하고, 세부 정책 문서는 예외 상황이 생겼을 때만 `references/`에서 읽어옵니다.

---

## 4. 최신 에이전트 런타임의 표준 스킬 디렉토리 구조

Claude Code, Antigravity, Semantic Kernel 같은 에이전트 런타임은 스킬을 흩어진 텍스트 프롬프트가 아니라 **독립적인 파일시스템 패키지**로 관리합니다.

```text
skills/
└── git-release-manager/
    ├── SKILL.md               # [필수] 스킬 메타데이터(Frontmatter) 및 워크플로우 지침
    ├── scripts/               # [선택] 결정론적(Deterministic) 실행 헬퍼 스크립트
    │   ├── bump_version.py    # SemVer 유효성 검증 및 버전 태그 계산
    │   └── preflight_check.sh # Git 워킹 트리 청결도 및 CI 통과 여부 검사
    ├── references/            # [선택] 필요 시 참조하는 도메인 정책 문서
    │   ├── semver-rules.md    # 사내 시맨틱 버저닝 명세
    │   └── rollback-guide.md  # 릴리즈 실패 시 비상 롤백 절차
    └── examples/              # [선택] Few-shot 실행 모범 사례
        └── release-demo.md
```

- **`SKILL.md`**: 진입점(Entrypoint)입니다. YAML Frontmatter에 발동 조건을 적고, 본문에 실행 순서, 검증 게이트, 명시적 금지 사항을 기술합니다.
- **`scripts/`**: LLM이 취약한 정밀 연산, 문자열 파싱, 스키마 검증을 Python·Bash·Node.js로 고정해 둡니다. 모델은 스크립트를 실행하고 `stdout` 결과만 해석합니다.
- **`references/`**: 에러 코드 표, 릴리즈 정책, API 규격처럼 방대한 문서를 분리해 평상시 컨텍스트 비용을 줄입니다.

---

## 5. 실전 구현 예제: 프로덕션급 `SKILL.md` 명세

아래는 사내 Git 릴리즈 배포를 사전 검증, 결정론적 버전 계산, 명시적 롤백 가드레일과 함께 패키징한 `SKILL.md` 예시입니다.

````markdown
---
name: git-release-manager
description: Git 저장소의 변경 사항을 분석하여 시맨틱 버저닝(SemVer) 기반 릴리즈 태그를 발행하고 GitHub Release 및 변경 이력을 자동 배포합니다.
required_tools:
  - run_command
  - read_file
  - write_to_file
tags: [git, release, semver, cicd]
---

# Git Release Manager Skill

## 1. 개요 및 사전 조건 (Pre-flight Checks)
이 스킬은 현재 저장소의 미커밋 변경 사항이 없고, 기본 브랜치(main)의 최신 커밋이 CI 테스트를 통과한 상태에서만 실행되어야 합니다.

작업을 시작하기 전 반드시 아래 스크립트를 먼저 실행하여 검증하세요:
```bash
bash scripts/preflight_check.sh
```
- 출력이 `PREFLIGHT_PASS`가 아닐 경우 작업을 즉시 중단하고 사용자에게 실패 사유를 보고하세요.

## 2. 표준 릴리즈 워크플로우

### Step 1: 릴리즈 버전 결정
1. 직전 Git 태그를 조회합니다:
   ```bash
   git describe --tags --abbrev=0
   ```
2. 직전 태그 이후 발생한 커밋 로그를 확인합니다:
   ```bash
   git log $(git describe --tags --abbrev=0)..HEAD --oneline
   ```
3. `scripts/bump_version.py`를 실행하여 커밋 컨벤션(feat, fix, breaking change) 기반 다음 버전을 산출합니다:
   ```bash
   python3 scripts/bump_version.py --target-type auto
   ```

### Step 2: 릴리즈 노트 생성 및 검증
- 수집된 커밋 중 `docs:`나 `chore:`는 제외하고, 사용자 관점의 변경점(`feat:`, `fix:`)만 요약하여 `CHANGELOG.md` 상단에 추가합니다.
- 작성된 변경점은 `references/semver-rules.md`의 카테고리 분류 정책을 준수해야 합니다.

### Step 3: Git 태그 발행 및 원격 푸시
1. 변경 이력 파일을 커밋합니다:
   ```bash
   git add CHANGELOG.md
   git commit -m "docs: 릴리즈 vX.Y.Z 변경 이력 갱신"
   ```
2. 주석이 포함된(Annotated) 태그를 생성합니다:
   ```bash
   git tag -a vX.Y.Z -m "Release vX.Y.Z"
   ```
3. 원격 저장소에 커밋과 태그를 푸시합니다:
   ```bash
   git push origin main --follow-tags
   ```

## 3. 예외 처리 및 롤백 절차
- 원격 저장소 푸시 중 충돌(Conflict)이 발생할 경우 로컬에 생성된 태그를 즉시 삭제하세요:
  ```bash
  git tag -d vX.Y.Z
  ```
- 임의로 `git push --force` 명령을 실행하는 것은 엄격히 금지됩니다.
````

> `SKILL.md` 안에 금지 명령(`--force`)과 명시적 롤백 절차(`git tag -d`)를 함께 적어 두면, 중간 실패 시 에이전트가 임의로 파괴적인 복구 명령을 시도하는 사고를 크게 줄일 수 있습니다.
{: .prompt-tip }

---

## 6. 언제 스킬로 패키징하고, 언제 쓰지 말아야 하는가

스킬 캡슐화는 세 가지 공학적 이점을 제공합니다.

1. **결정론적 신뢰성**: 정규식 검증, SemVer 계산, 린트 검사를 `scripts/`에 위임해 LLM은 상태 판단과 도구 순서 제어에만 집중합니다.
2. **컨텍스트 효율**: 점진적 로딩 덕분에 기본 프롬프트를 가볍게 유지하면서도 수십 개의 도메인 워크플로우를 지원할 수 있습니다.
3. **팀 역량 자산화**: 시니어 엔지니어의 릴리즈 체크리스트와 디버깅 절차를 Git으로 버전 관리하고 PR로 리뷰할 수 있습니다.

반면 모든 작업을 스킬로 감싸는 것은 과잉 추상화입니다. 다음 상황에서는 스킬 계층을 두지 않는 편이 낫습니다.

- **일회성 작업**: 두 번 이상 반복하지 않을 작업이라면 짧은 직접 프롬프트가 작성과 유지보수 모두 빠릅니다.
- **LLM 판단이나 분기가 전혀 없는 100% 결정론적 작업**: 입력과 절차가 완전히 고정되어 있다면 LLM을 거치지 말고 일반 쉘 스크립트, Makefile, GitHub Actions 워크플로우로 구현합니다.
- **단일 도구 호출만 감싼 얇은 래퍼**: `"git status를 실행하라"` 수준의 스킬은 간접 계층과 색인 토큰만 늘릴 뿐 가치가 없습니다.

> **운영 함정: 모호한 `description`으로 인한 오발동(False Trigger)과 스킬 충돌**  
> 여러 스킬의 `description`에 `"코드 품질을 점검합니다"`, `"Git 작업을 돕습니다"`처럼 포괄적인 문구를 쓰면 에이전트가 관련 없는 요청에서도 스킬을 중복 로딩해 컨텍스트가 오염되고 지침이 충돌합니다. 각 스킬의 `description`에는 구체적인 발동 조건(파일 형식, 대상 작업, 제외 범위)을 명확히 적고, 중복되는 역할은 하나의 스킬로 통합해야 합니다.
{: .prompt-warning }

---

## 7. 정리 및 스킬 설계 체크리스트

에이전트 시스템의 신뢰성은 더 큰 모델만 도입해서 확보되지 않습니다. 의도(Prompt), 절차(Skill), 실행(Tool) 사이의 경계를 어떻게 설계하느냐가 실무 완성도를 좌우합니다.

팀 저장소에 새 스킬을 배포하기 전 아래 항목을 점검해 보시기 바랍니다.

- [ ] Frontmatter `description`에 명확한 발동 조건과 적용 범위를 적어 다른 스킬과의 오발동·충돌을 막았는가?
- [ ] 정밀 계산, 문자열 파싱, 스키마·린트 검증처럼 LLM이 실수하기 쉬운 단계를 `scripts/`의 결정론적 코드로 분리했는가?
- [ ] 방대한 정책 표나 예외 규정은 `references/`로 분리해 일반 실행 시 컨텍스트 비용을 줄였는가?
- [ ] `SKILL.md`에 사전 중단 조건(Pre-flight Gate), 금지 명령, 실패 시 롤백 절차를 명시했는가?

팀 내부에 스킬이 늘어나 수동 복사 관리가 한계에 다다랐다면, GitHub 저장소 기반 버전 관리와 의존성 배포 구조는 [GitHub 기반 에이전트 스킬 마켓플레이스 배포와 버전 관리 구조](/posts/agent-skills-marketplace-github-distribution/)에서 이어서 확인할 수 있습니다.

### 참고 자료

- Agent Skills Open Specification:
  {% linkpreview "https://agentskills.io/" %}
- Anthropic Engineering — Effective context engineering for AI agents:
  {% linkpreview "https://www.anthropic.com/engineering/effective-context-engineering-for-ai-agents" %}
