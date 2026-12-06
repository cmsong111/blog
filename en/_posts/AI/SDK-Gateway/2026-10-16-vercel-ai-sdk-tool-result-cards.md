---
title: "Getting an answer after a tool call in Vercel AI SDK"
description: "Follow a stock lookup from input to result and into the next model call. Test missing products, tool errors, and the effect of the AI SDK step limit."
date: 2026-10-16 00:30:00 +0900
tags: [ai, tool-calling, frontend, testing]
alt_url: /posts/vercel-ai-sdk-tool-result-cards/
---

> A chat can receive a stock lookup result and finish without an assistant sentence. In an AI SDK 7 test, one model step executed the lookup. A second step received the tool result and produced the reply.

## Find where the answer stops

Ask a chat how many units of `SKU-42` are in stock. The model requests a call to `lookupStock`, a server-side tool. When the lookup returns zero, the chat can display `0 in stock` immediately. If you want the model to read that value and explain it, the model needs another turn with the tool result in its input.

A tool result can update a card on its own. That can be enough for a read-only widget that already knows how to label a quantity. For a chat that also needs an assistant reply, check whether the result became part of the next model request. Each call has a `toolCallId`, so you can follow its progress even if the model calls the same tool name several times.

## Count model steps and tool executions separately

When `streamText` receives a tool call, it checks the arguments against the tool's input schema and can run the server's `execute` function. The first step can contain the initial model request and that tool execution. The default stopping condition is `isStepCount(1)`. The tool result can already be in the UI stream when that first model step ends.

Setting `stopWhen: isStepCount(2)` makes room for a second model step when the first finishes with a result to feed back. In the local test, AI SDK put the tool result in the second model request and paired it with `lookup-1`. A two-step limit sets an upper bound. If the model completes the reply immediately, the setting leaves that single step sufficient. [Multi-step tool calling](https://ai-sdk.dev/docs/ai-sdk-core/tools-and-tool-calling#multi-step-calls-using-stopwhen) · [The AI SDK 7 helper rename](https://ai-sdk.dev/docs/migration-guides/migration-guide-7-0#stop-condition-helper-rename-stepcountis---isstepcount)

## Read the tool part before rendering the card

Here is `tools.mjs`. A tool named `lookupStock` accepts a SKU and calls the supplied `lookup` function. The function returns a numeric quantity or `undefined` for an unknown SKU. The UI stream maps lookup errors to a public message.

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

The test reads updated messages with `readUIMessageStream` and gets the card's label from the current tool part. An existing product with zero units still has `found: true`. An unknown product produces `found: false` as a valid tool result. A lookup exception moves the part into an error state.

| Situation | Tool part state | Label |
| --- | --- | --- |
| The model is writing the arguments | `input-streaming` | `Preparing lookup` |
| Arguments are ready and the result is pending | `input-available` | `Looking up stock` |
| Zero units or an unknown SKU | `output-available` | `0 in stock` or `SKU not found` |
| Lookup exception or invalid input | `output-error` | Error text carried by the tool part |

## Test one step against two

In a new directory, use Node.js 22 and save the implementation above as `tools.mjs`. This test runs the same lookup with a limit of one and two steps. When the second model call runs, the test checks its input. Save it as `tools.test.mjs`.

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

The full local experiment on December 3, 2026 produced the results below. The model and lookup responses were fixed in each case.

```text
lookup-1 · input-streaming → input-available → output-available · steps=1/2 · 0 in stock
output-available · SKU not found
output-error · The inventory lookup could not be completed.
output-error · executions=0 · model steps=2
```

Both step limits produced a tool result in the first test. With a one-step limit, the assistant had no text part. With two steps, the next model request contained `{ found: true, quantity: 0 }` under the same `lookup-1` ID. The fixed second model response then produced `Inventory checked.`. For the invalid argument case, the model reached two steps while the lookup function ran zero times. Counting model calls alone would miss that validation stopped the lookup.

## Choose what the chat should deliver

- When the lookup result is enough, render it as soon as the tool part arrives. When an assistant sentence is part of the feature, check that the next model request includes the result.
- Keep a missing product, a zero quantity, and a failure distinguishable in the UI. Record the underlying server error separately from the short message people see in chat.
- Update repeated calls by their `toolCallId`. This test checks the SDK's state updates and model input with fixed responses. Evaluate the resulting prose with the model you plan to use.

{% linkpreview "https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-tool-usage" %}
