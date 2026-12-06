---
title: "Validating streamed objects before saving with AI SDK and Zod"
description: "Stream a support-ticket classification and see how AI SDK 7 and Zod handle truncated JSON, invalid categories, and a valid-looking ticket ID."
date: 2026-10-19 00:40:00 +0900
tags: [ai, structured-output, json-schema, testing]
alt_url: /posts/vercel-ai-sdk-zod-structured-summary/
---

> A support dashboard can show `billing` while a model is still writing JSON. In a local AI SDK 7 test, the same reply produced a readable preview and then failed validation because the closing brace never arrived.

## Decide when a classification can be saved

A support dashboard asks the model to classify one ticket. The result carries a `ticketId` and a `category`. The allowed categories are `billing` and `technical`. Staff can see a preview while generation proceeds. The app saves the classification after it checks the completed response.

Consider a preview whose category is `bil`. Showing those characters tells the operator something is arriving. Assigning the ticket to a team at that point gives an unfinished string operational meaning. Even a completed response can point at the wrong ticket. If the app submitted `T-42` and got `T-99` back, both IDs fit the same format. The application needs enough context to decide whether the response belongs to the request.

Those decisions happen at three points in the example.

| Stage | What it can establish | Next action |
| --- | --- | --- |
| `partialOutputStream` | A value can be recovered from the JSON so far | Update the preview |
| `await result.output` | The complete response parses and passes the Zod schema | Hand the object to the application's check |
| Application check | The returned ticket matches the source ticket | Save the classification |

## Follow the two JSON parsing paths

The example passes `Output.object({ schema })` to `streamText`. As the text accumulates, the partial-output parser tries to recover a JSON value from it. It can yield a value before the model closes the current string or object. The final-output parser expects complete JSON. It parses the final string, then validates the resulting value against the schema. A failure in either part rejects `result.output`. [Parsing implementation in AI SDK 7.0.187](https://github.com/vercel/ai/blob/2052b77ab22e6a6f86389752557e260db939d152/packages/ai/src/generate-text/output.ts)

Providers that support structured generation can use a schema to guide the generation itself. The [Gemini JSON Schema example](/en/posts/gemini-structured-output-json-schema/) shows that provider boundary. For the local test here, the model substitutes exactly the chunks the test supplies. This makes it possible to test what the application does when it receives a bad output, even if a particular provider would usually prevent that output.

Wait for the final output before the UI marks the result as ready. Counting fields in the preview can give a misleading signal because a truncated response can appear to contain every required field. The third case below exercises that condition.

## Check the result against the original ticket

The complete `structured.mjs` below uses Zod to check the ID's format and the allowed categories. `ticket.id` comes from the caller and identifies the ticket being processed. The call to `save` follows both the schema check and the ID check.

```javascript
import { Output, streamText } from 'ai'
import { z } from 'zod'

export const triageSchema = z.object({
  ticketId: z.string().regex(/^T-\d+$/),
  category: z.enum(['billing', 'technical']),
})

export class TicketMismatchError extends Error {
  constructor() {
    super('The returned ticket ID differs from the source.')
    this.name = 'TicketMismatchError'
  }
}

export async function triageTicket({ model, ticket, onPreview, save }) {
  const result = streamText({
    model,
    prompt: `Classify support ticket ${ticket.id}: ${ticket.text}`,
    output: Output.object({ schema: triageSchema }),
    maxRetries: 0,
  })

  for await (const draft of result.partialOutputStream) {
    onPreview(draft)
  }

  const final = await result.output
  if (final.ticketId !== ticket.id) {
    throw new TicketMismatchError()
  }

  await save(final)
  return final
}
```

If the server already knows which row it will update, the output schema can omit `ticketId`. The server can supply the original ID directly to the save function. If you send a batch and need identifiers in the response, check that they belong to the submitted batch and decide how to handle duplicates. This reproduction checks one reply for one ticket.

## Test whether each response reaches the save function

In a new directory, use Node.js 22 and save the implementation above as `structured.mjs`. This test omits the closing brace. It checks that the preview yields a category and the save callback stays untouched. Save it as `structured.test.mjs`.

```javascript
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { NoObjectGeneratedError, simulateReadableStream } from 'ai'
import { MockLanguageModelV4 } from 'ai/test'
import { triageTicket } from './structured.mjs'

test('truncated JSON can yield a preview but cannot be saved', async () => {
  const chunks = [
    { type: 'text-start', id: 'text-1' },
    { type: 'text-delta', id: 'text-1', delta: '{"ticketId":"T-42","category":"billing"' },
    { type: 'text-end', id: 'text-1' },
    {
      type: 'finish',
      finishReason: { unified: 'stop', raw: 'stop' },
      usage: { inputTokens: {}, outputTokens: {} },
    },
  ]
  const model = new MockLanguageModelV4({
    doStream: async () => ({ stream: simulateReadableStream({ chunks }) }),
  })
  const previews = []
  const records = []
  await assert.rejects(triageTicket({
    model,
    ticket: { id: 'T-42', text: 'My invoice was charged twice.' },
    onPreview: draft => previews.push(draft),
    save: final => records.push(final),
  }), error => NoObjectGeneratedError.isInstance(error))

  assert.equal(previews[0].category, 'billing')
  assert.deepEqual(records, [])
})
```

```bash
npm init -y
npm install --save-exact ai@7.0.187 zod@4.6.7
node --test structured.test.mjs
```

The full local experiment on December 3, 2026 produced the results below. Each case feeds fixed events to the SDK.

```text
preview={"ticketId":"T-42","category":"bil"} · saved={"ticketId":"T-42","category":"billing"}
preview=shipping · error=AI_NoObjectGeneratedError · saved=0
preview=billing · error=AI_NoObjectGeneratedError · saved=0
schema=valid · returned=T-99 · source=T-42 · saved=0
```

The first test splits a valid response inside the word `billing`. The app sees `bil` in the first preview and saves a complete `billing` classification. The second test sends syntactically valid JSON with `shipping`. Zod rejects the category. The third case omits the last brace. The preview shows `billing`, and final JSON parsing fails. Both failures match `NoObjectGeneratedError.isInstance(error)` and leave the save array empty.

The fourth result passes `triageSchema.safeParse` with `T-99`. Comparing it with the source ticket `T-42` raises `TicketMismatchError` before saving. Checking the save call matters here. An error that occurs after a write would leave a different outcome for the operator, even if the request ultimately rejected.

## Connect the result to the support workflow

- Give the preview a generating state. Update the saved classification and enable actions that depend on it after the final checks and save.
- Keep final-output errors, ticket mismatches, and write errors distinguishable in the caller. If the UI keeps a failed preview visible, label it so staff can tell it apart from a saved classification.
- Evaluate whether the model assigns the right category before using the result to route tickets automatically. A `billing` value can pass Zod and belong to the right ticket while still being a poor classification. The four local cases exercise the write conditions with fixed responses. Use labeled support examples to evaluate categorization.

{% linkpreview "https://ai-sdk.dev/docs/ai-sdk-core/generating-structured-data" %}
