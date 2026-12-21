---
title: "ReAct 패턴 기반 AI 에이전트 추론 루프와 실행 흐름"
description: "단순 1회성 함수 호출을 넘어 모델이 스스로 생각(Thought), 행동(Action), 관찰(Observation)을 반복하며 복합 문제를 해결하는 ReAct 패턴의 아키텍처와 자기 교정 메커니즘, 선택 기준을 분석합니다."
date: 2025-11-17 12:00:00 +0900
tags: [ai, llm, ai-agent]
alt_url: /en/posts/react-pattern-agentic-reasoning-loop/
mermaid: true
---

> [1회성 Function Calling](/posts/llm-tool-use-and-function-calling-mechanisms/)이 호스트가 정해준 단일 도구 호출에 초점을 맞춘다면, AI 에이전트는 중간 결과를 관찰해 다음 행동을 동적으로 결정하는 추론 루프에서 시작합니다. 이 글에서는 Yao et al.(2022)이 제안한 **ReAct(Reasoning + Acting)** 패턴의 상태 전이, Kotlin 기반 제한 루프(Runner) 구현, 도구 실패 시 자기 교정(Self-Correction), 그리고 실무 도입 시 선택 기준과 방어 장치를 정리합니다.

---

## 1. Single-turn 도구 호출과 ReAct 에이전트의 구조적 차이

단순한 Function Calling(Single-turn)과 자율 에이전트(Multi-turn Agentic Loop)의 차이는 **"다음에 어떤 도구를 호출할지 누가 결정하는가"**에 있습니다.

```text
[Single-turn Function Calling]
사용자 질문 -> 도구 호출 1회 -> 결과 반환 -> 답변 종료
(흐름이 고정되어 있으며, 선행 작업 결과에 따라 새로운 도구를 탐색하는 분기가 불가능함)

[Agentic ReAct Loop]
사용자 질문 -> [Thought -> Action -> Observation] x N -> 종료 조건 충족 -> 최종 답변
(이전 도구 실행 결과(Observation)를 보고 다음 행동을 모델 스스로 동적으로 결정함)
```

예를 들어 `"지난달 VIP 고객 중 이탈 징후가 있는 사용자를 조회해서, 최근 결제 실패 원인을 로그에서 확인한 뒤 담당 매니저에게 슬랙 알림을 보내줘"`라는 요청은 단일 API 호출로 처리할 수 없습니다.

1. CRM API를 호출해 VIP 고객 목록을 조회합니다.
2. 반환 데이터에서 이탈 징후 조건을 만족하는 고객을 추려냅니다.
3. 추출한 고객 ID로 결제 로그 서버 API를 호출합니다.
4. 로그 분석 결과를 요약해 슬랙 웹훅 API로 알림을 전송합니다.

앞 단계의 출력이 다음 단계의 입력 인자로 이어져야 하며, 중간에 데이터가 비어 있거나 `400`/`404` 오류가 나면 경로를 바꿔야 합니다. **ReAct 패턴**은 LLM의 내부 추론(Thought)과 외부 도구 실행(Action/Observation)을 하나의 루프로 엮어 이런 동적 분기를 처리합니다.

---

## 2. ReAct 패턴의 핵심 구조: Thought → Action → Observation

ReAct는 단순한 프롬프트 요령이 아니라, 상태를 누적하며 종료 조건에 수렴하는 **상태 머신(State Machine)**으로 이해하는 편이 정확합니다.

```mermaid
flowchart TD
    A["사용자 목표 입력"] --> B["1. Thought: 상태 평가 및 계획"]
    B --> C{"종료 조건 충족?"}
    C -->|"아니오"| D["2. Action: 도구 선택 및 호출"]
    D --> E["3. Observation: 실행 결과 수집"]
    E --> B
    C -->|"예"| F["Final Answer 반환 및 종료"]
```

각 단계는 명확한 역할을 나눕니다.

1. **Thought(추론)**: 도구를 바로 호출하지 않고, 현재까지 확보한 정보와 부족한 정보가 무엇인지 텍스트로 정리합니다. 이 단계가 빠지면 모델이 성급하게 잘못된 도구를 호출하거나 맥락과 무관한 인자를 생성하는 빈도가 높아집니다.
2. **Action(행동)**: 앞선 Thought에 따라 실행할 도구 이름과 JSON 인자를 결정합니다(예: `lookup_user_logs(userId="VIP-8901", days=30)`).
3. **Observation(관찰)**: 호스트가 실제 도구를 실행해 얻은 응답이나 에러 문자열을 컨텍스트에 주입합니다. 이 관찰 결과가 다음 `Thought`의 근거(Ground Truth)가 됩니다.

---

## 3. ReAct 에이전트 실행 엔진(Runner) 설계와 종료 조건

에이전트 루프는 절대 무한정 실행되도록 두어서는 안 됩니다. **최대 반복 횟수(`maxIterations`)**, **전체 실행 타임아웃**, **도구 예외 포착**을 강제하는 제어기(Runner)로 감싸야 합니다.

```kotlin
// src/main/kotlin/com/example/ai/agent/ReActAgentRunner.kt
package com.example.ai.agent

import org.slf4j.LoggerFactory
import org.springframework.stereotype.Component

data class AgentExecutionResult(
    val finalAnswer: String,
    val totalIterations: Int,
    val history: List<AgentStep>
)

data class AgentStep(
    val iteration: Int,
    val thought: String?,
    val actionName: String?,
    val actionArguments: String?,
    val observation: String?
)

@Component
class ReActAgentRunner(
    private val llmClient: AgentLlmClient,
    private val toolDispatcher: AgentToolDispatcher
) {
    private val log = LoggerFactory.getLogger(javaClass)
    private val maxIterations = 8

    fun run(userGoal: String): AgentExecutionResult {
        val history = mutableListOf<AgentStep>()
        var currentContext = "User Goal: $userGoal\n"

        for (iteration in 1..maxIterations) {
            log.info("ReAct 루프 시작: Step {} / {}", iteration, maxIterations)

            // 1. LLM 호출 (Thought 및 Action 결정)
            val stepDecision = llmClient.decideNextStep(currentContext)

            // 2. 종료 조건 검사 (Finish Action 또는 Final Answer 도출)
            if (stepDecision.isFinished) {
                log.info("목표 달성 감지 (Finish Condition 충족)")
                history.add(AgentStep(iteration, stepDecision.thought, null, null, null))
                return AgentExecutionResult(
                    finalAnswer = stepDecision.finalAnswer ?: "요청이 완료되었습니다.",
                    totalIterations = iteration,
                    history = history
                )
            }

            // 3. Action 실행 및 Observation 획득
            val toolName = stepDecision.toolName ?: throw IllegalStateException("도구 이름 누락")
            val arguments = stepDecision.arguments ?: "{}"

            val observation = try {
                toolDispatcher.execute(toolName, arguments)
            } catch (ex: Exception) {
                log.warn("도구 실행 실패: tool={}, error={}", toolName, ex.message)
                "Error: 도구 실행 중 오류가 발생했습니다: ${ex.message}"
            }

            // 4. 컨텍스트 누적
            val stepRecord = AgentStep(
                iteration = iteration,
                thought = stepDecision.thought,
                actionName = toolName,
                actionArguments = arguments,
                observation = observation
            )
            history.add(stepRecord)

            // 다음 턴을 위한 컨텍스트 업데이트
            currentContext += """
                Thought: ${stepDecision.thought}
                Action: $toolName($arguments)
                Observation: $observation
            """.trimIndent() + "\n"
        }

        // 최대 횟수 초과 시 안전한 Fallback
        log.error("최대 반복 횟수({}) 초과로 인한 루프 강제 종료", maxIterations)
        return AgentExecutionResult(
            finalAnswer = "주어진 반복 횟수 내에 작업을 완전히 종료하지 못했습니다. 현재까지 확인된 내용만 정리합니다.",
            totalIterations = maxIterations,
            history = history
        )
    }
}
```

### 종료 조건(Finish Condition) 설계

에이전트가 작업을 언제 멈출지 판별하는 방식은 크게 두 가지입니다.

1. **전용 Finish 도구 등록**: 도구 목록에 `finish(final_response="...")` 같은 가상 도구를 포함합니다. 모델이 충분한 근거를 모으면 일반 API 대신 `finish`를 호출하고 러너가 루프를 종료합니다.
2. **네이티브 `finish_reason` 또는 접두사 감지**: 네이티브 Function Calling API를 쓸 때는 `tool_calls` 없이 `finish_reason == "stop"`이 반환되면 종료합니다. 텍스트 기반 ReAct 프롬프트에서는 `Final Answer:` 접두사를 파싱해 종료를 감지합니다.

> **루프 폭주(Infinite Loop) 방어 원칙**  
> 외부 API가 계속 빈 배열을 반환하면 모델이 동일한 `(toolName, arguments)` 조합을 반복 호출하며 토큰을 소진하는 경우가 잦습니다. `maxIterations` 상한선만 두지 말고, 호스트 러너에 **동일 호출 중복 검사(Cycle Detection)**를 추가해 직전과 완전히 같은 호출이 반복되면 경고 Observation을 주입하거나 즉시 중단해야 합니다.
{: .prompt-warning }

---

## 4. 도구 실패 시 자율 복구: 자기 교정(Self-Correction)

고정된 배치 스크립트는 외부 API가 `404 Not Found`나 `400 Bad Request`를 반환하면 즉시 실패합니다. 반면 ReAct 루프에서는 예외 메시지 자체가 `Observation`으로 전달되므로, 모델이 다음 `Thought`에서 원인을 해석하고 인자나 도구를 바꿔 재시도할 수 있습니다.

```mermaid
flowchart TD
    A["1회차 Action: fetch_billings(1024)"] --> B["Observation: 404 (USR- 접두사 필요)"]
    B --> C["2회차 Thought: 접두사 누락 확인"]
    C --> D["2회차 Action: fetch_billings(USR-1024)"]
    D --> E["Observation: 200 OK 청구 내역"]
    E --> F["Final Answer 작성"]
```

실제 트레이스에서는 검색 결과가 비어 있을 때 다른 도구로 전환하는 식의 자기 교정도 일어납니다.

```text
[Step 1]
Thought: 고객 '김철수'의 전화번호를 알아내기 위해 주소록 검색 API를 호출한다.
Action: search_contacts(name="김철수")
Observation: [] (검색 결과 0건)

[Step 2]
Thought: 정확한 이름 검색으로 결과가 나오지 않았다. 혹시 사내 조직도 검색 도구인 search_employee가 더 적합할 수 있다. 도구를 전환해 재검색한다.
Action: search_employee(query="김철수")
Observation: [{"empId": "EMP-9921", "dept": "플랫폼개발팀", "phone": "010-XXXX-5678"}]

[Step 3]
Thought: 조직도에서 'EMP-9921' 김철수 님의 연락처를 성공적으로 찾았다. 추가 도구 호출 없이 최종 답변을 작성한다.
Final Answer: 플랫폼개발팀 김철수 님의 사내 연락처는 010-XXXX-5678 입니다.
```

자기 교정 성공률을 높이려면 도구에서 예외를 `"요청 실패"`처럼 모호하게 삼키지 말아야 합니다. 누락된 접두사, 허용되는 Enum 값, 날짜 포맷 같은 **구체적인 수정 힌트**를 `Observation`에 담아 돌려줘야 모델이 추측 없이 다음 호출을 고칠 수 있습니다.

---

## 5. 방식별 비교와 언제 ReAct를 쓰지 말아야 하는가

모든 AI 기능에 ReAct 루프가 적합한 것은 아닙니다. 작업의 예측 가능성, 단계 수, 비용 허용 범위에 따라 아래 세 가지 패턴을 구분해 선택합니다.

| 비교 항목 | 단일 추론 (Single-turn) | ReAct 루프 | Plan-and-Execute |
| :--- | :--- | :--- | :--- |
| **제어 흐름** | 질문 → (선택적 1회 도구 호출) → 응답 | 단계마다 Observation을 보고 즉흥 분기 | 먼저 전체 계획을 세운 뒤 단계별 실행·재계획 |
| **지연 시간** | 낮음 (1~2회 LLM 호출) | 중간~높음 (단계 수만큼 순차 왕복) | 높음 (계획·실행·검증 호출 분리) |
| **토큰 비용** | 낮음 | 스텝 누적에 따라 선형~이차 증가 | 계획 모델과 경량 실행 모델 분리로 제어 가능 |
| **적합한 작업** | 단순 조회, 요약, 1회성 도구 호출 | 중간 결과에 따라 다음 조회가 달라지는 진단·탐색 | 5단계 이상 장기 리서치, 코드베이스 대규모 변경 |
| **주요 리스크** | 중간 실패 시 복구 불가 | 무한 루프, 컨텍스트 팽창 | 초기 계획이 틀어졌을 때 재계획 비용 증가 |

### 언제 ReAct를 쓰지 말아야 하는가

- **순서가 고정된 결정론적 파이프라인**: 3단계 ETL이나 정해진 승인 절차처럼 매번 같은 순서로 실행되는 작업은 일반 코드나 워크플로우 엔진으로 구현합니다. 확률적 라우팅을 끼워 넣으면 지연 시간과 장애 지점만 늘어납니다.
- **단일 조회로 끝나는 요청**: 의도가 명확하고 호출할 API가 하나뿐이라면 1회성 Function Calling이 더 빠르고 디버깅도 단순합니다.
- **짧은 응답 SLA가 필수인 동기 API**: ReAct는 스텝마다 LLM 네트워크 왕복과 도구 실행이 누적되므로 전체 응답 시간이 쉽게 수 초에서 수십 초로 늘어납니다. 동기 API에서 쓰려면 독립 도구는 병렬 호출로 묶고, 사용자에게는 SSE로 중간 진행 상태를 스트리밍해야 합니다.
- **승인 없는 파괴적 상태 변경**: 환불, 계정 삭제, 프로덕션 설정 변경 같은 고위험 도구는 ReAct 루프가 자율적으로 실행하도록 두지 말고 반드시 [Human-in-the-Loop(HITL) 승인 게이트](/posts/human-in-the-loop-hitl-and-agent-safety/)를 결합해야 합니다.

> **운영 함정: 컨텍스트 팽창(Context Bloat)과 토큰 폭증**  
> 루프가 5~6회를 넘어가면 이전 스텝의 모든 Thought, Action, Observation이 매 턴 입력 토큰으로 중복 전송됩니다. 도구가 수십 KB의 JSON 배열을 그대로 반환하면 비용이 급증하고 모델이 앞선 제약 조건을 놓치게 됩니다. 호스트 디스패처에서 필요한 필드만 남기는 **프로젝션(Field Filtering)**과 출력 길이 상한(Truncation), 그리고 누적 토큰 예산(Token Budget) 제한을 반드시 함께 적용해야 합니다.
{: .prompt-warning }

---

## 6. 정리 및 운영 체크리스트

ReAct 패턴은 LLM이 중간 결과를 관찰하며 동적으로 분기하고 오류를 복구할 수 있게 해주는 실용적인 에이전트 구조입니다. 다만 자율 루프의 유연함은 결정론적 안전장치(`maxIterations`, 중복 호출 감지, 토큰 예산, HITL)와 함께 설계할 때 비로소 프로덕션에서 안정적으로 동작합니다.

실무에 ReAct 루프를 배포하기 전 아래 항목을 점검해 보시기 바랍니다.

- [ ] 러너에 `maxIterations`(보통 5~10회)와 요청 전체의 wall-clock 타임아웃, 토큰 예산 상한을 모두 설정했는가?
- [ ] 동일한 `(toolName, arguments)` 쌍이 연속 호출될 때 이를 감지해 경고하거나 중단하는 Cycle Detection 로직이 있는가?
- [ ] 도구 실행 실패 시 추상적인 에러 문구 대신 모델이 인자를 고칠 수 있는 구체적인 오류 원인을 `Observation`으로 반환하는가?
- [ ] 대용량 도구 응답을 히스토리에 넣기 전에 호스트에서 필요한 필드만 프로젝션하고 길이를 제한하는가?
- [ ] 모든 `AgentStep`의 도구 이름, 소요 시간, 입출력 토큰 수를 구조화 로그로 남겨 사후 디버깅이 가능한가?

### 참고 자료

- ReAct 원 논문 (Yao et al., 2022, ICLR 2023):
  {% linkpreview "https://arxiv.org/abs/2210.03629" %}
- Anthropic Engineering — Building effective agents:
  {% linkpreview "https://www.anthropic.com/engineering/building-effective-agents" %}
