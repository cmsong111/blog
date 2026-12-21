---
title: "Building autonomous agents with the ReAct reasoning loop"
description: "How the ReAct pattern combines reasoning, tool execution, finish conditions, and self-correction in a bounded multi-turn agent loop."
date: 2025-11-17 12:00:00 +0900
tags: [ai, llm, ai-agent]
alt_url: /posts/react-pattern-agentic-reasoning-loop/
mermaid: true
---

> Single-turn function calling lets a host run one predetermined tool step, but real backend tasks rarely finish in one call. This post explains how the ReAct (Reasoning + Acting) pattern turns an LLM into a bounded, self-correcting agent loop, along with a Kotlin runner, pattern selection criteria, and the production safeguards I enforce.

---

## 1. Single-turn tool calling vs. a ReAct loop

The structural difference between [single-turn function calling](/en/posts/llm-tool-use-and-function-calling-mechanisms/) and a multi-turn agent comes down to who decides the next step.

```text
[Single-turn Function Calling]
User prompt -> 1 tool call -> Tool output -> Final answer
(Fixed flow; can't inspect intermediate data and branch to a new tool)

[Agentic ReAct Loop]
User prompt -> [Thought -> Action -> Observation] x N -> Finish condition -> Final answer
(The model inspects each Observation and dynamically chooses the next Action)
```

Consider a request like: `"Find VIP customers showing churn signals last month, check our payment logs for their recent failures, and alert their account manager on Slack."`

No single API handles that end to end:

1. Query the CRM API for VIP customers.
2. Filter the returned records for churn signals.
3. Extract those customer IDs and query the payment log service.
4. Draft a summary from the logs and post it to the Slack webhook API.

Each step's output becomes the next step's input. If a query returns empty results or throws a `400`, the workflow has to adapt instead of crashing. Proposed by Yao et al. (2022), the **ReAct** pattern interleaves internal reasoning with external actions so the model can steer through these branches on its own.

---

## 2. Inside the Thought, Action, and Observation cycle

ReAct works best when you treat it as a bounded state machine rather than a prompt trick.

```mermaid
flowchart TD
    A["User goal input"] --> B["1. Thought: Assess state & plan"]
    B --> C{"Goal met?"}
    C -->|"No"| D["2. Action: Select tool & args"]
    D --> E["3. Observation: Capture output"]
    E --> B
    C -->|"Yes"| F["Return Final Answer & exit"]
```

Each phase owns a clear job inside the loop:

1. **Thought (internal reasoning)**: Before invoking anything, the model summarizes what it knows so far and states what it still needs. Writing out the rationale acts as a brake against premature or irrelevant tool calls and lowers hallucination rates.
2. **Action (tool invocation)**: Based on the thought, the model picks a concrete tool and generates structured arguments—for example, `lookup_user_logs(userId="VIP-8901", days=30)`.
3. **Observation (environment feedback)**: The host runs the tool and feeds the raw output—or error message—back into the context window. That observation becomes ground truth for the next `Thought`.

---

## 3. Implementing a bounded ReAct runner and finish conditions

Never let an agent loop run unbounded. I wrap the ReAct cycle in a runner that enforces a hard `maxIterations` ceiling and catches tool exceptions so the model can inspect failures instead of crashing the request thread.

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
            log.info("Starting ReAct step {}/{}", iteration, maxIterations)

            // 1. Ask the LLM for the next Thought and Action
            val stepDecision = llmClient.decideNextStep(currentContext)

            // 2. Check finish condition (Finish action or Final Answer)
            if (stepDecision.isFinished) {
                log.info("Finish condition met at step {}", iteration)
                history.add(AgentStep(iteration, stepDecision.thought, null, null, null))
                return AgentExecutionResult(
                    finalAnswer = stepDecision.finalAnswer ?: "Request completed.",
                    totalIterations = iteration,
                    history = history
                )
            }

            // 3. Execute the Action and capture the Observation
            val toolName = stepDecision.toolName ?: throw IllegalStateException("Missing tool name")
            val arguments = stepDecision.arguments ?: "{}"

            val observation = try {
                toolDispatcher.execute(toolName, arguments)
            } catch (ex: Exception) {
                log.warn("Tool execution failed: tool={}, error={}", toolName, ex.message)
                "Error: Tool execution failed with message: ${ex.message}"
            }

            // 4. Record the step and append it to the running context
            val stepRecord = AgentStep(
                iteration = iteration,
                thought = stepDecision.thought,
                actionName = toolName,
                actionArguments = arguments,
                observation = observation
            )
            history.add(stepRecord)

            currentContext += """
                Thought: ${stepDecision.thought}
                Action: $toolName($arguments)
                Observation: $observation
            """.trimIndent() + "\n"
        }

        // Safe fallback when the iteration budget is exhausted
        log.error("Force-stopping ReAct loop after reaching maxIterations ({})", maxIterations)
        return AgentExecutionResult(
            finalAnswer = "Could not complete the task within the iteration limit. Returning partial findings.",
            totalIterations = maxIterations,
            history = history
        )
    }
}
```

### Controlling finish conditions

Deciding *when* to stop is just as important as deciding which tool to call. Most production runners rely on one of two exit mechanisms:

1. **Dedicated finish tool**: Register a virtual tool such as `finish(final_response="...")` alongside your real tools. Once the model has enough evidence, it calls `finish` and the runner exits cleanly.
2. **Native `finish_reason` or prefix detection**: With native function-calling APIs, the runner exits when `finish_reason` is `"stop"` and no `tool_calls` are emitted. With text-based ReAct prompts, the parser watches for a `Final Answer:` prefix.

> **Defending against infinite loops**  
> Models occasionally get stuck calling the same tool with identical arguments when a downstream service keeps returning empty results. Always pair `maxIterations` with **cycle detection** in your host runner: if the model repeats the exact `(toolName, arguments)` pair twice in a row, inject a warning observation telling it to try another path or abort the loop immediately.
{: .prompt-warning }

---

## 4. Self-correction when tool calls fail

The biggest advantage of ReAct over hardcoded orchestration scripts is recovery from predictable tool errors. In a static batch job, a `404 Not Found` or `400 Bad Request` kills the pipeline. In a ReAct loop, the error message becomes the `Observation`, giving the model a chance to fix its own input on the next turn.

```mermaid
flowchart TD
    A["Attempt 1: fetch_billings(1024)"] --> B["Observation: 404 (Needs USR- prefix)"]
    B --> C["Thought: Missing prefix detected"]
    C --> D["Attempt 2: fetch_billings(USR-1024)"]
    D --> E["Observation: 200 OK invoice list"]
    E --> F["Synthesize Final Answer"]
```

Here's what a self-correction trace looks like when a contact search returns nothing and the agent switches to another tool:

```text
[Step 1]
Thought: Look up customer 'Alex Park' in the address book to get a phone number.
Action: search_contacts(name="Alex Park")
Observation: [] (0 results found)

[Step 2]
Thought: The external contact directory returned nothing. Alex Park might be an internal employee—try search_employee instead.
Action: search_employee(query="Alex Park")
Observation: [{"empId": "EMP-9921", "dept": "Platform Engineering", "phone": "555-014-5678"}]

[Step 3]
Thought: Found EMP-9921 in Platform Engineering. I have everything needed to answer.
Final Answer: Alex Park (Platform Engineering) can be reached at 555-014-5678.
```

Don't swallow exception details into generic `"Operation failed"` strings. Returning specific, actionable error messages—such as missing ID prefixes, valid enum values, or expected date formats—gives the model concrete signal to repair its next call instead of guessing blindly.

---

## 5. Comparing agent patterns and when not to use ReAct

ReAct isn't the default answer for every LLM feature. Pick between single-turn inference, a ReAct loop, and Plan-and-Execute based on how predictable the workflow is and how much latency you can afford:

| Dimension | Single-turn inference | ReAct loop | Plan-and-Execute |
| :--- | :--- | :--- | :--- |
| **Control flow** | Prompt -> optional single tool call -> reply | Step-by-step branching driven by each Observation | Draft full plan upfront, then execute and replan |
| **Latency** | Low (1–2 LLM calls) | Moderate to high (sequential round-trips per step) | High (separate planning, execution, and review passes) |
| **Token cost** | Low | Grows with every appended step in history | Controllable by pairing a planner with a smaller executor |
| **Best fit** | Direct lookups, summaries, single-tool tasks | Open-ended diagnostics where step 2 depends on step 1 | Long multi-step research or multi-file refactors |
| **Primary risk** | Can't recover from mid-flow errors | Runaway loops and context bloat | Replanning overhead if early assumptions fail |

### When not to use a ReAct loop

- **Fixed deterministic pipelines**: A three-step ETL job or a fixed approval sequence doesn't benefit from probabilistic routing. Standard application code or a workflow engine is faster, cheaper, and easier to test.
- **Single lookups with clear intent**: If one API call answers the user's question, stick to single-turn function calling to cut latency and token spend.
- **Tight synchronous latency SLAs**: Each ReAct iteration adds a full LLM round-trip plus tool execution time, pushing wall-clock time past 10–20 seconds quickly. When you do use ReAct in user-facing apps, combine independent lookups with [parallel tool calling](/en/posts/llm-tool-use-and-function-calling-mechanisms/) and stream intermediate `Thought` and `Action` status updates over SSE so users know the request isn't hung.
- **Unchecked destructive writes**: Never let an autonomous loop issue refunds, delete records, or mutate production configs on its own. Gate state-changing tools behind a [Human-in-the-Loop (HITL) approval step](/en/posts/human-in-the-loop-hitl-and-agent-safety/).

> **Production pitfall: Context bloat and runaway token bills**  
> Every ReAct iteration re-sends all prior `Thought`, `Action`, and `Observation` entries as input tokens. If a single database tool dumps a 40 KB JSON array into history, input tokens spike sharply by step 4 and the model starts dropping earlier constraints. Apply **field projection** and length truncation inside the host dispatcher, summarize older observations on longer runs, and enforce a per-run token budget alongside `maxIterations`.
{: .prompt-warning }

---

## 6. Summary and production checklist

ReAct gives an LLM a structured way to reason over live tool outputs, branch dynamically, and recover from common input or lookup failures. In production, its reliability depends entirely on the deterministic guardrails you wrap around the loop.

Before deploying a ReAct runner to production, verify these five checks:

- [ ] Enforce `maxIterations` (typically 5–10), a per-run wall-clock timeout, and a cumulative token budget in the host runner.
- [ ] Add cycle detection for repeated `(toolName, arguments)` pairs so empty responses can't trap the agent in an infinite loop.
- [ ] Return specific, actionable validation errors in `Observation` so the model can self-correct without guessing.
- [ ] Project and truncate large tool payloads in the host dispatcher before appending them to conversation history.
- [ ] Log every `AgentStep` with tool name, latency, and input/output token counts so you can diagnose slow or looping runs after deployment.

### References

- ReAct: Synergizing Reasoning and Acting in Language Models (Yao et al., 2022):
  {% linkpreview "https://arxiv.org/abs/2210.03629" %}
- Anthropic Engineering — Building effective agents:
  {% linkpreview "https://www.anthropic.com/engineering/building-effective-agents" %}
