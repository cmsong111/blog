---
title: "Vercel AI SDK에서 도구 결과를 표시하고 모델 답변 이어가기"
description: "재고 조회 결과를 채팅에 표시하고 모델이 결과를 읽어 답하도록 구성합니다. Vercel AI SDK 7에서 한 단계와 두 단계, 재고 0개와 조회 실패를 테스트합니다."
date: 2026-10-16 00:30:00 +0900
tags: [ai, tool-calling, frontend, testing]
alt_url: /en/posts/vercel-ai-sdk-tool-result-cards/
---

> 재고 조회 결과가 도착했는데 답변 문장이 비어 있을 수 있습니다. Vercel AI SDK 7의 재현에서 모델 한 단계로 도구가 실행됐고, 두 번째 모델 단계를 허용하자 같은 조회 결과가 다음 모델 요청에 들어갔습니다.

> Node.js 22, `ai@7.0.187`, `zod@4.6.7` 환경에서 재현했습니다.
{: .prompt-info }

## 재고는 표시되는데 답변이 없는 경우

채팅에 “SKU-42 재고가 몇 개예요?”라고 물으면 모델이 서버의 `lookupStock` 도구를 호출합니다. 조회가 끝난 시점에 화면은 `0 in stock`을 표시할 수 있습니다. 하지만 이 결과를 읽고 “현재 재고가 없어 재입고 알림을 신청할 수 있습니다” 같은 자연어 문장으로 이어서 설명하려면 모델 호출이 한 번 더 필요합니다.

실무에서는 UI 카드와 모델 답변의 역할을 분리해 설계하는 편이 안전합니다. 카드와 답변 문장의 도착 시점이 독립적이라면, 두 번째 모델 응답이 오기 전이라도 도구 결과가 도착한 즉시 화면에 재고 수치를 먼저 렌더링할 수 있습니다. 반대로 모델의 후속 요약 문장이 필수인 제품이라면 도구 결과가 실제로 다음 모델 요청의 `tool` 역할 메시지에 들어갔는지까지 테스트로 검증해야 합니다. 또한 사용자가 한 문장에 여러 SKU를 동시에 물었을 때 같은 이름의 도구(`lookupStock`)가 여러 번 호출될 수 있으므로, 진행 상태와 결과 카드는 도구 이름이 아니라 호출별 `toolCallId`를 키로 묶어 갱신해야 상태가 덮어씌워지지 않습니다.

### 단계 상한 선택 기준과 다단계 호출을 피해야 하는 경우

`stopWhen`에 넘기는 단계 상한은 단순한 재시도 횟수가 아니라 응답 지연 시간, 토큰 비용, 그리고 사용자 경험을 직접 바꿉니다.

| 설정 | 실행 흐름 | 적합한 UI 패턴 | 주요 트레이드오프 |
| :--- | :--- | :--- | :--- |
| **`isStepCount(1)` (기본값)** | 모델 1회 → 도구 실행 후 종료 | 재고·날씨·주문 상태처럼 구조화된 카드만 보여주면 충분한 위젯 | 지연과 비용이 최소이지만 후속 자연어 답변 문장이 생성되지 않음 |
| **`isStepCount(2)`** | 모델 1회 → 도구 실행 → 모델 2회 요약 | 도구 카드 표시와 함께 결과를 설명하는 일반 대화형 챗봇 | 2번째 모델 호출 비용과 왕복 지연이 추가됨 |
| **`isStepCount(N)` (`N >= 3`)** | 여러 도구를 연쇄 호출하는 에이전트 루프 | 조회 결과에 따라 후속 검색·계산이 필요한 복합 질의 | 잘못된 인자나 반복 실패 시 모델 호출이 상한까지 누적되어 비용과 지연이 급증 |

**언제 다단계 도구 호출(`isStepCount(2+)` 이상)을 쓰지 말아야 하는가**: 읽기 전용 조회 카드만으로 사용자가 원하는 정보(수량, 상태, 링크)가 완전히 전달되는 대시보드형 채팅이라면 굳이 두 번째 모델 호출을 열어 지연 시간과 토큰 비용을 두 배로 늘릴 필요가 없습니다. 또한 결제·삭제처럼 부작용(Side Effect)이 있는 쓰기 도구는 모델이 결과를 보고 스스로 재시도 루프를 돌지 않도록 단계 상한을 보수적으로 제한하고 사용자 확인 단계를 분리해야 합니다.

## 도구 실행과 후속 모델 호출의 경계

`streamText`가 도구 호출을 받으면 등록된 입력 스키마를 확인하고 서버의 `execute`를 실행합니다. 모델이 도구를 호출하는 것과 도구가 서버에서 실행되는 것은 첫 번째 모델 단계에 포함될 수 있습니다. 기본값인 `isStepCount(1)`은 첫 모델 단계가 끝나면 멈춥니다. 도구 결과가 스트림에 들어갔더라도 모델이 이를 읽고 다시 답하는 단계는 생기지 않습니다.

`stopWhen: isStepCount(2)`는 조건이 맞을 때 두 번째 모델 단계까지 허용합니다. 이번 입력에서 SDK는 첫 번째 호출의 도구 결과를 모델 메시지에 추가했습니다. 두 번째 호출에서 확인한 결과에도 `lookup-1` ID가 들어 있습니다. 모델이 처음부터 문장으로 답하면 단계 상한을 늘려도 도구 호출이 강제되지는 않습니다. [다단계 도구 호출](https://ai-sdk.dev/docs/ai-sdk-core/tools-and-tool-calling#multi-step-calls-using-stopwhen) · [AI SDK 7의 함수 이름 변경](https://ai-sdk.dev/docs/migration-guides/migration-guide-7-0#stop-condition-helper-rename-stepcountis---isstepcount)

## 조회 결과를 UI 메시지 조각에서 읽기

다음 `tools.mjs`는 읽기 전용 도구와 화면에 표시할 문구를 정의합니다. `lookup`은 재고 수량을 숫자로 돌려주고, 상품을 찾지 못했을 때는 `undefined`를 반환합니다. 오류 문구는 UI로 보내기 전에 변환합니다.

```javascript
import { isStepCount, streamText, toUIMessageStream, tool } from 'ai'
import { z } from 'zod'

export function inventoryStream({ model, question, lookup, maxSteps = 2 }) {
  const tools = {
    lookupStock: tool({
      description: 'Read current stock for a SKU.',
      inputSchema: z.object({ sku: z.string().regex(/^SKU-\d+$/) }),
      execute: async ({ sku }) => {
        const quantity = await lookup(sku)
        return quantity === undefined ? { found: false } : { found: true, quantity }
      },
    }),
  }

  const { stream } = streamText({
    model,
    instructions: 'Look up the requested SKU and explain its stock status.',
    prompt: question,
    tools,
    stopWhen: isStepCount(maxSteps),
    maxRetries: 0,
  })

  return toUIMessageStream({
    stream,
    tools,
    onError: () => 'The inventory lookup could not be completed.',
  })
}

export function stockLabel(part) {
  if (part.type !== 'tool-lookupStock') return
  switch (part.state) {
    case 'input-streaming':
      return 'Preparing lookup'
    case 'input-available':
      return 'Looking up stock'
    case 'output-available':
      return part.output.found ? `${part.output.quantity} in stock` : 'SKU not found'
    case 'output-error':
      return part.errorText
  }
}
```

`readUIMessageStream`은 도구 조각이 갱신될 때 조각을 포함한 메시지를 내보냅니다. 예제는 각 조각의 `state`로 표시 문구를 정합니다. 재고 0일 때도 조회 자체는 성공했으므로 `found`가 `true`입니다. 상품이 없을 때는 `found: false`로 성공 결과를 보내고, 조회 중 예외가 나면 오류 상태를 보냅니다.

| 관찰한 상황 | 조각 상태 | 표시 결과 |
| --- | --- | --- |
| 모델이 도구 인자를 쓰는 중 | `input-streaming` | `Preparing lookup` |
| 입력이 준비되고 결과를 기다리는 중 | `input-available` | `Looking up stock` |
| 재고 0개 또는 상품을 찾지 못함 | `output-available` | `0 in stock` 또는 `SKU not found` |
| 조회 예외 또는 잘못된 도구 인자 | `output-error` | 조각에 담긴 오류 문구 |

## 한 단계와 두 단계를 재현하기

Node.js 22에서 새 디렉터리를 만들고 위 구현을 `tools.mjs`로 저장합니다. 아래 테스트는 같은 조회에 단계 상한을 1과 2로 바꾸고, 두 번째 모델 요청이 있을 때 그 입력을 검사합니다. 코드는 `tools.test.mjs`로 저장합니다.

```javascript
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { readUIMessageStream, simulateReadableStream } from 'ai'
import { MockLanguageModelV4 } from 'ai/test'
import { inventoryStream, stockLabel } from './tools.mjs'

function finish(reason) {
  return {
    type: 'finish',
    finishReason: { unified: reason, raw: reason },
    usage: { inputTokens: {}, outputTokens: {} },
  }
}

test('step two receives the lookup result', async () => {
  const toolCallId = 'lookup-1'
  for (const maxSteps of [1, 2]) {
    const calls = [
      [
        { type: 'tool-call', toolCallId, toolName: 'lookupStock', input: '{"sku":"SKU-42"}' },
        finish('tool-calls'),
      ],
      [finish('stop')],
    ]
    const model = new MockLanguageModelV4({
      doStream: calls.map(chunks => ({ stream: simulateReadableStream({ chunks }) })),
    })
    const stream = inventoryStream({
      model, question: 'How many units of SKU-42 are in stock?', lookup: async () => 0, maxSteps,
    })

    let last
    for await (const message of readUIMessageStream({ stream, terminateOnError: true })) {
      last = message
    }
    const part = last.parts.find(part => part.type === 'tool-lookupStock')
    assert.equal(stockLabel(part), '0 in stock')
    assert.equal(part.toolCallId, toolCallId)
    assert.equal(model.doStreamCalls.length, maxSteps)

    if (maxSteps === 2) {
      const result = model.doStreamCalls[1].prompt.find(message => message.role === 'tool').content[0]
      assert.equal(result.toolCallId, toolCallId)
      assert.deepEqual(result.output, { type: 'json', value: { found: true, quantity: 0 } })
    }
  }
})
```

```bash
npm init -y
npm install --save-exact ai@7.0.187 zod@4.6.7
node --test tools.test.mjs
```

2026년 12월 3일에 실행한 전체 로컬 실험에서는 아래 조건도 확인했습니다. 모델과 조회 응답은 실험별로 고정했습니다.

```text
lookup-1 · input-streaming → input-available → output-available · steps=1/2 · 0 in stock
output-available · SKU not found
output-error · The inventory lookup could not be completed.
output-error · executions=0 · model steps=2
```

첫 테스트에서 한 단계와 두 단계 모두 도구 결과를 얻었습니다. 한 단계에는 assistant의 텍스트 조각이 없었습니다. 두 단계에서는 다음 모델 요청에 `{ found: true, quantity: 0 }`이 `lookup-1`의 결과로 들어갔고, 모의 응답 `Inventory checked.`가 도착했습니다. 잘못된 도구 인자에는 조회 함수가 0회 실행됐지만 이 모의 입력에서는 모델 호출이 2회 발생했습니다. 모델 단계와 도구 실행 횟수를 별도 지표로 보는 이유입니다.

## 운영 함정과 도구 연동 전 점검 체크리스트

> **도구 응답 스키마 변경과 부분 실패 UI 처리 주의**: 대화 기록을 DB에 저장해 과거 채팅 세션을 다시 불러오는 앱에서는 도구 `output` 스키마를 바꿀 때(예: `quantity` 필드명 변경이나 중첩 객체 도입) 이전 메시지의 `part.output`을 렌더링하다가 런타임 오류가 나기 쉽습니다. 도구 출력에는 버전 필드나 방어적 파싱을 두고, 한 턴에 두 개 이상의 도구가 병렬 호출되어 일부만 `output-error`로 끝나는 부분 실패(Partial Failure) 상황에서도 성공한 카드는 그대로 유지하고 실패한 `toolCallId` 카드만 독립적으로 오류 상태를 표시하도록 UI를 격리해야 합니다.
{: .prompt-warning }

실제 채팅 화면에 도구 결과 카드를 붙이기 전에 아래 네 가지를 점검합니다.

- [ ] **단계 상한과 제품 요구 일치**: 카드만 표시하면 충분하면 `isStepCount(1)`을 유지하고, 모델 설명 문장이 필요하면 `isStepCount(2)`에서 두 번째 요청에 도구 결과가 전달되는지 단위 테스트로 검증했는가?
- [ ] **정상 0건·미존재·실행 실패 구분**: 재고 `0`(`found: true, quantity: 0`), 미존재(`found: false`), 서버 예외(`output-error`)를 UI와 서버 로그에서 서로 다른 상태로 분리했는가?
- [ ] **`toolCallId` 기준 상태 격리와 부분 실패 대응**: 같은 도구가 여러 번 호출되어도 `toolCallId`별로 카드를 렌더링하고, 일부 호출만 실패해도 나머지 정상 카드를 깨뜨리지 않는가?
- [ ] **도구 출력 스키마 하위 호환성**: 저장된 과거 대화의 `tool-*` 조각을 다시 열 때 필드 누락이나 스키마 변경으로 렌더러가 크래시하지 않도록 방어 코드를 두었는가?

{% linkpreview "https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-tool-usage" %}
