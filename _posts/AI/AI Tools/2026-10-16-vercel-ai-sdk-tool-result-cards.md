---
title: "Vercel AI SDK에서 도구 결과를 표시하고 모델 답변 이어가기"
description: "재고 조회 결과를 채팅에 표시하고 모델이 결과를 읽어 답하도록 구성합니다. Vercel AI SDK 7에서 한 단계와 두 단계, 재고 0개와 조회 실패를 테스트합니다."
date: 2026-10-16 00:30:00 +0900
tags: [ai, tool-calling, frontend, testing]
alt_url: /en/posts/vercel-ai-sdk-tool-result-cards/
---

> 재고 조회 결과가 도착했는데 답변 문장이 비어 있을 수 있습니다. Vercel AI SDK 7의 재현에서 모델 한 단계로 도구가 실행됐고, 두 번째 모델 단계를 허용하자 같은 조회 결과가 다음 모델 요청에 들어갔습니다.

## 재고는 표시되는데 답변이 없는 경우

채팅에 “SKU-42 재고가 몇 개예요?”라고 물으면 모델이 서버의 `lookupStock` 도구를 호출합니다. 조회가 끝난 시점에 화면은 `0 in stock`을 표시할 수 있습니다. 이 결과를 읽고 문장으로 설명하는 데에는 모델 호출이 한 번 더 필요할 수 있습니다.

카드와 답변 문장의 도착 시점이 독립적이라면, 답변에 의존하지 않고 재고를 표시할 수 있습니다. 모델 문장이 필요한 제품이라면 도구 결과가 다음 모델 호출까지 전달되는지도 확인해야 합니다. 같은 도구의 진행 상태를 표시할 때는 이름이 같은 호출을 하나로 합치지 않도록 호출별 `toolCallId`를 사용합니다.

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

## 도구를 붙이기 전에 정할 것

- 도구 결과만으로 화면 요구를 충족하면 첫 모델 단계에서 결과를 표시합니다. 답변 문장도 필요하면 다음 모델 호출의 입력까지 테스트합니다.
- 결과 없음, 수량 0, 실행 실패를 각각 기록합니다. 실패에 표시한 공개 문구와 서버에서 추적할 실제 원인을 구분합니다.
- 같은 이름의 도구가 반복 호출되면 `toolCallId`로 각 표시를 갱신합니다. 이번 예제의 한 도구 입력과 최종 답변은 고정되어 있으므로 실제 모델에서 원하는 답변을 만드는지는 별도로 평가합니다.

{% linkpreview "https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-tool-usage" %}
