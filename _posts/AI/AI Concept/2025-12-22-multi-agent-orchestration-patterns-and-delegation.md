---
title: "Multi-Agent 오케스트레이션 패턴과 에이전트 역할 분담 구조"
description: 단일 만능 에이전트의 컨텍스트 오염과 도구 선택 오류를 극복하기 위한 Supervisor-Worker, Router, Handoff 3대 오케스트레이션 패턴과 작업 공간 격리 아키텍처를 살펴봅니다.
date: 2025-12-22 12:00:00 +0900
tags: [ai, ai-agent, architecture]
alt_url: /en/posts/multi-agent-orchestration-patterns-and-delegation/
mermaid: true
---

> LLM 기반 에이전트 시스템에서 가장 흔히 겪는 실패는 모든 역할과 도구를 하나의 만능 에이전트(Monolithic Agent)에 몰아넣는 것입니다. 이 글에서는 단일 에이전트의 컨텍스트 오염과 도구 선택 오류를 해소하는 **Supervisor-Worker, Router, Handoff(Swarm)** 3대 오케스트레이션 패턴을 비교하고, 구조화된 Agent-to-Agent(A2A) 메시지와 Git Worktree 기반 작업 공간 격리 설계를 정리합니다.

---

## 1. 단일 만능 에이전트의 한계와 병목

초기 LLM 에이전트 프로토타입은 대개 단일 모델 인스턴스에 파일 읽기·쓰기, 웹 검색, Git 조작, 코드 분석, 데이터베이스 쿼리까지 모든 도구를 한꺼번에 바인딩해 시작합니다. 간단한 데모에서는 잘 동작하지만, 작업 단계가 길어지면 세 가지 구조적 병목이 연쇄적으로 발생합니다.

```text
[단일 만능 에이전트의 실패 루프]
방대한 시스템 프롬프트 + 수십 개 도구 바인딩
       ▼
컨텍스트 윈도우 오염 (원본 로그·HTML·검색 결과 누적)
       ▼
도구 선택 오류(Tool Selection Error) & 초기 제약 망각
       ▼
불필요한 재시도 반복 -> 토큰 비용 급증 및 응답 지연
```

1. **컨텍스트 윈도우 오염 (Context Bloat & Poisoning)**: 에이전트가 탐색 과정에서 읽은 수천 줄의 웹 문서와 빌드 로그가 대화 이력에 그대로 쌓입니다. 정작 코드를 수정할 시점에는 토큰 한도에 가까워지고, 앞선 제약을 놓치는 'Lost in the Middle' 현상이 나타납니다.
2. **도구 선택 오류 증가**: 단일 호출에 바인딩된 도구가 20~30개를 넘어가면 모델이 유사한 스키마를 혼동해 엉뚱한 함수를 부르거나 필수 인자를 빠뜨립니다.
3. **추론 비용과 지연시간 증가**: 간단한 상태 확인 명령을 한 번 실행할 때도 이전 턴에 누적된 수만 토큰 전체를 다시 전송해야 하므로 비용과 레이턴시가 매 턴 불어납니다.

이를 해결하는 기본 원칙은 **관심사의 분리(Separation of Concerns)**입니다. 하나의 과부하된 에이전트를 역할별 경량 에이전트로 나누고, 명시적인 오케스트레이션 패턴으로 조율합니다.

---

## 2. 멀티 에이전트 3대 오케스트레이션 패턴

에이전트 간 협업 구조는 제어 흐름을 누가 쥐는지, 컨텍스트를 얼마나 엄격히 격리해야 하는지에 따라 세 가지로 나뉩니다. 아래 흐름도는 컨텍스트 격리가 가장 명확한 Supervisor-Worker 기반의 작업 분해와 결과 집계 경로를 요약한 것입니다.

```mermaid
flowchart TD
    Req["복합 작업 요청"] --> Sup["Supervisor (작업 분해·집계)"]
    Sup -->|"읽기 전용 탐색"| Res["Researcher (Inherit 모드)"]
    Sup -->|"격리 코드 수정"| Cod["Coder (Branch 모드)"]
    Res -.->|"정제된 요약 반환"| Sup
    Cod -.->|"검증된 Diff 반환"| Sup
    Sup --> Out["검증 후 최종 병합"]
```

### Supervisor-Worker 패턴 (계층형 위임)

중앙의 **Supervisor(감독관)** 에이전트가 목표를 세부 태스크로 분해하고, 전문화된 **Worker(작업자)**에게 위임한 뒤 결과를 취합하는 구조입니다.

- **핵심 장점**: 각 Worker는 자기 역할에 필요한 최소 도구(예: Coder는 파일 편집·빌드, Researcher는 읽기·검색)만 받습니다. 방대한 원본 HTML이나 긴 빌드 로그는 Worker 내부 컨텍스트에만 머물고, Supervisor에는 요약본만 돌아오므로 상위 컨텍스트가 깨끗하게 유지됩니다.
- **적합한 사례**: 대규모 코드베이스 리팩토링, 아키텍처 조사 후 마이그레이션 계획 수립, 멀티스텝 CI/CD 자동화.

### Router 패턴 (분기형 게이트웨이)

진입점의 경량 **Router**가 사용자 의도(Intent)를 한 번 분류해 가장 적합한 단일 전문 에이전트나 파이프라인으로 바로 넘기는 방식입니다.

- **핵심 장점**: 에이전트 간 다단계 왕복이 없어 레이턴시가 가장 낮습니다. 라우터 자체는 도구 호출이 필요 없으므로 경량 모델(Flash/Haiku 계열)로 빠르게 분류할 수 있습니다.
- **적합한 사례**: 고객 지원 챗봇(결제·기술지원·계정문의 분기), 복합 사내 검색(위키 vs 실시간 DB vs 공지사항).

### Handoff / Swarm 패턴 (피어 제어권 전환)

중앙 컨트롤러 없이 대등한 피어(Peer) 에이전트가 활성 세션 제어권을 동적으로 인계하는 방식입니다.

- **동작 방식**: `Triage Agent`가 대화를 받다가 환불 요청을 감지하면 `transfer_to_billing()`을 호출해 활성 제어권과 대화 상태를 `Billing Agent`로 넘깁니다.
- **핵심 장점**: 중앙 플래너를 수정하지 않고도 전문 에이전트를 추가하기 쉽고, 대화형 세션이 자연스럽게 이어집니다.
- **적합한 사례**: 멀티 도메인 상담 데스크, 순차적 티켓 처리 워크플로우.

---

## 3. 패턴 비교 매트릭스와 멀티 에이전트 도입 금지 기준

| 비교 항목 | Supervisor-Worker | Router | Handoff (Swarm) |
| :--- | :--- | :--- | :--- |
| **제어 구조** | 계층형 (중앙 통제) | 단발성 분기 (게이트웨이) | 분산형 (수평 인계) |
| **컨텍스트 격리도** | **최상** (요약본만 수집) | 상 (에이전트별 독립 세션) | 중 (대화 상태 전달 필요) |
| **에이전트당 도구 수** | 3~5개 이하 | 5개 내외 | 3~7개 |
| **평균 레이턴시** | 중~높음 (다단계 호출) | **최저** (1회 라우팅 후 직행) | 빠름 (단일 에이전트 활성) |
| **실패 복구력** | 높음 (감독관이 재할당 가능) | 보통 (실패 시 재라우팅 필요) | 보통 (무한 인계 방지 장치 필요) |

### 언제 멀티 에이전트를 쓰지 말아야 하는가

모든 AI 기능에 멀티 에이전트를 기본값으로 적용할 필요는 없습니다. 필요한 도구가 5개 이하이고, 몇 턴 안에 작업이 끝나며, 대용량 원본 로그를 컨텍스트에 끌어오지 않는다면 잘 설계된 **단일 에이전트**가 더 단순하고 빠르며 디버깅 비용도 낮습니다. 멀티 에이전트 구조는 메시지 직렬화, 핸드오프 누락, 조율 레이턴시라는 운영 비용을 동반하므로, 실제로 단일 에이전트에서 컨텍스트 오염이나 도구 혼동이 관찰될 때 도입하는 것이 타당합니다.

---

## 4. Agent-to-Agent(A2A) 통신 메시지 설계

에이전트 간 협업에서 raw 문자열만 주고받으면 발신 주체, 작업 성공 여부, 산출물 위치를 추적하기 어렵습니다. 구조화된 메시지 봉투(Message Envelope)를 두면 오케스트레이션 상태를 명확히 관리할 수 있습니다.

```kotlin
// src/main/kotlin/com/example/agent/orchestration/model/AgentMessage.kt
package com.example.agent.orchestration.model

import java.time.Instant
import java.util.UUID

enum class MessageType {
    TASK_ASSIGNMENT, // 작업 할당 (Supervisor -> Worker)
    TASK_PROGRESS,   // 중간 진행 보고 (Worker -> Supervisor)
    TASK_COMPLETE,   // 완료 및 최종 요약 반환 (Worker -> Supervisor)
    TASK_FAILED,     // 에러 보고 (Worker -> Supervisor)
    PEER_HANDOFF     // 제어권 전환 (Agent -> Agent)
}

data class AgentMessage(
    val messageId: String = UUID.randomUUID().toString(),
    val senderId: String,
    val recipientId: String,
    val type: MessageType,
    val summary: String,
    val payload: Map<String, Any> = emptyMap(),
    val timestamp: Instant = Instant.now()
)
```

프로세스 내부의 경량 메시지 규약을 넘어 서로 다른 팀·런타임에 배포된 원격 에이전트끼리 표준 프로토콜로 통신해야 한다면 **A2A(Agent2Agent) v1.0 프로토콜** 같은 원격 에이전트 간 경계, 도구 호출 계층(MCP), 그리고 내부 서브에이전트 위임을 명확히 구분해 설계하는 편이 안전합니다.

### 메시지 전달 시 지켜야 할 두 가지 원칙

1. **원본 로그 분리**: Worker가 수집한 수천 줄의 컴파일 로그나 응답 본문은 아티팩트 파일에 저장하고, `TASK_COMPLETE`의 `summary`에는 핵심 요약과 파일 경로만 담습니다.
2. **비동기 타임아웃과 취소**: Supervisor는 Worker를 무한 블로킹 대기하지 않고 코루틴·이벤트 루프에서 타임아웃을 걸어 응답 없는 Worker를 즉시 중단할 수 있어야 합니다.

---

## 5. 독립 작업 공간 격리(Workspace Branching) 전략

병렬 코딩 에이전트에서 가장 까다로운 장애는 두 Worker가 같은 디렉토리를 동시에 수정할 때 발생하는 **경쟁 상태(Race Condition)**와 **반쪽짜리 diff 오염**입니다.

```mermaid
sequenceDiagram
    autonumber
    participant Sup as Supervisor
    participant CoderA as Coder A (Feature)
    participant CoderB as Coder B (Refactor)
    participant FS as Git Worktree

    Sup->>FS: 워크트리 생성 (agent/feature-a, agent/refactor-b)
    Sup->>CoderA: Workspace A 바인딩 및 실행
    Sup->>CoderB: Workspace B 바인딩 및 실행
    par 독립 격리 환경 병렬 실행
        CoderA->>FS: Workspace A 수정 및 빌드
        CoderB->>FS: Workspace B 수정 및 빌드
    end
    CoderA-->>Sup: 완료 보고 (Diff 반환)
    CoderB-->>Sup: 완료 보고 (Diff 반환)
    Sup->>FS: 검증 후 변경사항 순차 병합
```

### 작업 공간 모드(Workspace Modes)

- **Inherit 모드**: 부모 에이전트와 같은 디렉토리를 공유합니다. 읽기 전용 리서처·리뷰어에만 제한적으로 사용합니다.
- **Branch 모드**: `git worktree`나 임시 복제본으로 독립된 워킹 트리를 만듭니다. Worker가 빌드를 깨뜨리거나 테스트에 실패해도 메인 작업 트리에는 영향 없이 디렉토리만 정리하면 됩니다.
- **Share 모드**: 기본 Git 객체 저장소는 공유하되 인덱스와 워킹 트리만 분리해 디스크 사용량을 아끼면서 브랜치 단위 작업을 격리합니다.

변경사항 병합 권한은 반드시 Supervisor에 단일화해야 합니다. Worker가 직접 메인 브랜치에 병합하거나 원격 저장소로 푸시하도록 허용하면 충돌 복구가 어려워집니다. 각 코딩 Worker는 브랜치 참조와 로컬 테스트 요약만 반환하고, Supervisor가 Diff를 순차 통합한 뒤 통합 테스트를 거쳐 임시 워크트리를 정리하는 흐름이 안전합니다.

---

## 6. 오케스트레이터 구현과 운영 함정

Kotlin 코루틴으로 읽기 전용 리서처(`INHERIT`)를 먼저 실행한 뒤, 그 요약 결과만 구현 워커(`BRANCH`)로 전달하는 Supervisor 오케스트레이터 예시입니다.

```kotlin
// src/main/kotlin/com/example/agent/orchestration/engine/SupervisorOrchestrator.kt
package com.example.agent.orchestration.engine

import com.example.agent.orchestration.model.AgentMessage
import com.example.agent.orchestration.model.MessageType
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import java.io.File
import java.util.UUID

data class SubagentSpec(
    val name: String,
    val role: String,
    val systemPrompt: String,
    val tools: List<String>,
    val workspaceMode: WorkspaceMode = WorkspaceMode.BRANCH
)

enum class WorkspaceMode { INHERIT, BRANCH, SHARE }

class SupervisorOrchestrator(
    private val baseWorkspaceDir: File
) {
    suspend fun executeComplexTask(taskDescription: String): String = coroutineScope {
        println("=== [Supervisor] 목표 분석 및 태스크 분해 시작 ===")
        
        // 1. 계획 수립: 작업을 독립적인 하위 태스크로 분해
        val subtasks = listOf(
            SubagentSpec(
                name = "research-worker",
                role = "Codebase Researcher",
                systemPrompt = "코드베이스 구조를 탐색하고 수정 포인트를 요약 보고합니다.",
                tools = listOf("view_file", "search_code"),
                workspaceMode = WorkspaceMode.INHERIT
            ),
            SubagentSpec(
                name = "code-worker",
                role = "Feature Developer",
                systemPrompt = "요구사항에 맞추어 실제 코드를 구현합니다.",
                tools = listOf("replace_file_content", "write_to_file", "run_build"),
                workspaceMode = WorkspaceMode.BRANCH
            )
        )

        // 2. Worker 실행 및 워크스페이스 바인딩
        val researchDeferred = async {
            val workspace = prepareWorkspace(subtasks[0])
            runWorker(subtasks[0], workspace, "기존 인증 모듈 의존성 분석")
        }

        val researchResult = researchDeferred.await()
        println("=== [Supervisor] 리서치 완료: 컨텍스트 오염 없이 요약 수신 ===")

        // 3. 리서치 결과를 기반으로 구현 Worker 실행
        val coderDeferred = async {
            val workspace = prepareWorkspace(subtasks[1])
            runWorker(
                subtasks[1],
                workspace,
                "리서치 요약(${researchResult.summary})을 바탕으로 리팩토링 진행"
            )
        }

        val coderResult = coderDeferred.await()
        "태스크 완료 보고:\n- 리서치: ${researchResult.summary}\n- 변경 내역: ${coderResult.summary}"
    }

    private fun prepareWorkspace(spec: SubagentSpec): File {
        return when (spec.workspaceMode) {
            WorkspaceMode.INHERIT -> baseWorkspaceDir
            WorkspaceMode.BRANCH -> {
                val branchDir = File(baseWorkspaceDir.parentFile, "workspaces/${spec.name}-${UUID.randomUUID().toString().take(8)}")
                branchDir.mkdirs()
                // git worktree add 또는 안전한 격리 스냅샷 생성
                println("[Workspace] ${spec.name} 전용 격리 공간 생성: ${branchDir.absolutePath}")
                branchDir
            }
            WorkspaceMode.SHARE -> baseWorkspaceDir
        }
    }

    private suspend fun runWorker(
        spec: SubagentSpec,
        workspace: File,
        instruction: String
    ): AgentMessage {
        println("[${spec.name}] 작업 시작: '$instruction' (경로: ${workspace.name})")
        // 실제 LLM 루프 및 도구 실행 수행 (가상 완료 반환)
        return AgentMessage(
            senderId = spec.name,
            recipientId = "supervisor",
            type = MessageType.TASK_COMPLETE,
            summary = "${spec.role} 작업 성공 완료 (산출물 검증 완료)",
            payload = mapOf("workspacePath" to workspace.absolutePath)
        )
    }
}
```

### 토폴로지 설정 외재화 (YAML)

모델 배정, 위임 횟수 제한, 허용 도구 목록은 코드에 하드코딩하지 않고 선언적 설정 파일로 분리해 두면 모델 교체나 권한 축소가 수월합니다.

```yaml
# config/orchestration-topology.yml
orchestrator:
  name: "project-supervisor"
  model: "claude-3-5-sonnet"
  delegation_limit: 5
  timeout_seconds: 600

workers:
  - id: "researcher"
    role: "Codebase Researcher"
    model: "claude-3-5-haiku" # 빠른 탐색용 경량 모델
    workspace_mode: "inherit"
    allowed_tools:
      - "view_file"
      - "search_web"
      - "code_search"
    max_tokens_per_turn: 4096

  - id: "developer"
    role: "Core Developer"
    model: "claude-3-5-sonnet" # 정밀한 추론용 고성능 모델
    workspace_mode: "branch"
    allowed_tools:
      - "write_to_file"
      - "replace_file_content"
      - "run_command"
    max_tokens_per_turn: 8192
```

> Supervisor와 Handoff 토폴로지 모두에 `delegation_limit`(최대 홉 수)과 `timeout_seconds` 상한을 반드시 강제해야 합니다. 상한이 없으면 두 피어 에이전트가 판단을 서로 떠넘기며 무한 루프에 빠져 API 예산을 빠르게 소진합니다.
{: .prompt-warning }

---

## 7. 정리 및 프로덕션 적용 체크리스트

에이전트를 무조건 하나로 키우기보다, 작고 명확한 책임을 가진 에이전트를 필요한 범위만큼 조율할 때 유지보수와 비용 예측이 가능해집니다. 멀티 에이전트 워크플로우를 프로덕션에 올리기 전 아래 항목을 점검합니다.

- [ ] 작업의 도구 수와 컨텍스트 크기를 확인해 단일 에이전트로 해결 가능한지 먼저 검토했는가?
- [ ] Worker의 대용량 원본 로그를 부모 컨텍스트에 그대로 넘기지 않고 요약과 아티팩트 경로만 전달하도록 분리했는가?
- [ ] 각 에이전트에 바인딩되는 도구를 역할별 5개 내외로 좁혀 스키마 혼동과 불필요한 권한을 줄였는가?
- [ ] 파일 쓰기 권한이 있는 Worker마다 `git worktree` 또는 브랜치 격리 공간을 할당해 동시 수정 충돌을 막았는가?
- [ ] 무한 위임 루프와 행(Hang)을 방지할 `delegation_limit`과 `timeout_seconds`를 설정에 명시했는가?

여러 에이전트가 병렬로 파일을 수정하고 명령을 실행하게 되면, 다음 과제는 파괴적 작업을 어떻게 통제할 것인가입니다. 이어지는 글([Human-in-the-Loop(HITL) 승인 흐름과 에이전트 권한 격리 설계](/posts/human-in-the-loop-hitl-and-agent-safety/))에서 위험 등급 분리와 승인 게이트 설계를 다룹니다.

{% linkpreview "https://git-scm.com/docs/git-worktree" %}

{% linkpreview "https://kotlinlang.org/docs/coroutines-basics.html" %}
