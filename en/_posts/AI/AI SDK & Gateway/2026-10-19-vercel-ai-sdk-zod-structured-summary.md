---
title: "Validating streamed objects before saving with AI SDK and Zod"
description: "Stream a support-ticket classification and see how AI SDK 7 and Zod handle truncated JSON, invalid categories, and a valid-looking ticket ID."
date: 2026-10-19 00:40:00 +0900
tags: [ai, structured-output, json-schema, testing]
alt_url: /posts/vercel-ai-sdk-zod-structured-summary/
---

> A support dashboard can show `billing` while a model is still writing JSON. In a local AI SDK 7 test, the same reply produced a readable preview and then failed validation because the closing brace never arrived.

## Decide when a classification can be saved

A support dashboard asks the model to classify one ticket. The result carries a `ticketId` and a `category`, where the allowed categories are `billing` and `technical`. Staff can see a preview while generation proceeds, and the app saves the classification only after it verifies the completed response.

What you can safely show in a live preview is different from what you can commit to a database. Consider a preview whose category is `bil`. Showing those characters tells the operator that output is arriving, yet routing the ticket based on an unfinished string sends a billing inquiry down the wrong queue. Even a completed, schema-valid response can point at the wrong record: if the app submitted `T-42` and the model returned `T-99`, both IDs match the same regex pattern. Your application code still needs to check that the response belongs to the original request.

Those checks happen at three distinct boundaries in the example:

| Stage | What it establishes | Next action on pass | Behavior on failure |
| :--- | :--- | :--- | :--- |
| `partialOutputStream` | A value can be recovered from the JSON received so far | Update the live preview | Never write; wait for final output |
| `await result.output` | The complete response parses and passes the Zod schema | Hand the object to the domain check | Reject with `NoObjectGeneratedError` |
| Application check | The returned `ticketId` matches the source ticket | Save the classification | Throw `TicketMismatchError` and skip write |

### When not to stream structured objects

You don't need `streamText` and `partialOutputStream` for every structured-output workflow. In background batch jobs, webhook handlers, or queue workers where no human watches the output arrive, streaming partial objects adds state-management complexity with zero UX benefit. Use a single non-streaming call (`generateText` with `Output.object`) so retries, logging, and error handling stay straightforward. Reserve structured streaming for interactive screens where perceived latency matters—and only when the UI clearly separates a live preview from a committed result.

| Approach | Perceived latency | UI state complexity | Best fit |
| :--- | :--- | :--- | :--- |
| `streamText` + `Output.object` | Fast first preview | Higher (must separate draft vs saved) | Interactive triage dashboards and live editors |
| `generateText` + `Output.object` | Waits for full JSON | Low (single resolved object or error) | Batch jobs, webhooks, background queue workers |
| Unstructured text + regex parsing | Fast token stream | Medium (fragile extraction) | Prototyping only; avoid for database writes |

In the local reproduction below, `maxRetries: 0` is set intentionally so each malformed or truncated fixture surfaces immediately without hiding behind SDK retry loops. In production, keep transport retries enabled for transient 5xx responses while handling schema or truncation errors explicitly.

---

## Follow the two JSON parsing paths

Passing `Output.object({ schema })` to `streamText` activates two separate parsing paths inside AI SDK:

- **Partial-output path (`partialOutputStream`)**: As text chunks accumulate, an optimistic partial JSON parser tries to recover readable fields even before the model closes the current string or object. That keeps the UI responsive while tokens arrive.
- **Final-output path (`result.output`)**: Once the stream ends, the SDK parses the complete string as strict JSON and validates the resulting object against the Zod schema. If syntax is truncated or a field violates the schema, `result.output` rejects with `NoObjectGeneratedError`. [Parsing implementation in AI SDK 7.0.187](https://github.com/vercel/ai/blob/2052b77ab22e6a6f86389752557e260db939d152/packages/ai/src/generate-text/output.ts)

Providers that support structured generation can also use a schema to constrain token generation itself. The [Gemini JSON Schema example](/en/posts/gemini-structured-output-json-schema/) shows that provider boundary. Even with provider-side schema constraints, output-token limits, dropped connections, and cross-record ID mix-ups still happen in production. In the local test here, a mock model emits fixed chunks so you can verify how the application behaves when bad output arrives, independent of any one provider's accuracy.

Wait for `await result.output` before the UI marks a classification as ready. Counting populated keys in `partialOutputStream` is a trap because a truncated JSON payload can appear to contain every required field while still missing its closing brace. The third test case below exercises that exact condition.

---

## Check the result against the original ticket

The complete `structured.mjs` below uses Zod to validate the ticket ID format (`^T-\d+$`) and allowed categories (`billing`, `technical`). `ticket.id` comes from the caller and identifies the record being processed. The call to `save` runs only after both the schema check and the source-ID comparison pass.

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

If the server already knows which single row it will update, omitting `ticketId` from the model schema and binding the caller's ID directly inside `save` removes an entire class of mismatch bugs. When you classify a batch in one prompt and need identifiers in the response, verify that every returned ID belongs to the submitted batch and define explicit rules for duplicate or missing entries. This reproduction focuses on the single-ticket boundary.

---

## Test whether each response reaches the save function

In a new directory with Node.js 22, save the implementation above as `structured.mjs`. The test below (`structured.test.mjs`) omits the closing brace to confirm that `partialOutputStream` still yields a `billing` preview while `result.output` rejects with `NoObjectGeneratedError` and leaves `save` untouched.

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

The full local experiment on December 3, 2026 exercised four cases using fixed stream events:

```text
preview={"ticketId":"T-42","category":"bil"} · saved={"ticketId":"T-42","category":"billing"}
preview=shipping · error=AI_NoObjectGeneratedError · saved=0
preview=billing · error=AI_NoObjectGeneratedError · saved=0
schema=valid · returned=T-99 · source=T-42 · saved=0
```

Each line confirms a specific write boundary:

1. **Split valid response**: The word `billing` arrives across chunks, so the first preview shows `bil`, and only the completed `billing` object reaches `save`.
2. **Disallowed enum value (`shipping`)**: The JSON syntax is valid, yet Zod rejects the category against `z.enum(['billing', 'technical'])`, raising `NoObjectGeneratedError` with zero writes.
3. **Truncated JSON without a closing brace**: The partial parser yields `billing` to the preview callback, while strict final parsing fails with `NoObjectGeneratedError` and leaves the `records` array empty.
4. **Format-valid wrong ID (`T-99`)**: The payload passes `triageSchema.safeParse`, yet comparing it against the source ticket `T-42` throws `TicketMismatchError` before `save` runs. Asserting that `save` was never called is essential—an error thrown after a write still leaves dirty state behind.

---

## Production pitfalls and support workflow checklist

Before wiring structured streaming into a live support dashboard, plan for how validation failures and truncated outputs behave under load.

> Never trigger database writes, ticket routing, or outbound webhooks inside `for await (const draft of result.partialOutputStream)`. Also avoid blindly increasing `maxRetries` when `NoObjectGeneratedError` stems from hitting an output token ceiling or an overly narrow regex—repeating the same request with identical limits burns tokens and adds latency without fixing the root cause.
{: .prompt-warning }

Before shipping a structured-stream workflow, check these five items:

- [ ] Label the live preview with an explicit generating state, and enable saved badges or downstream workflow buttons only after `await result.output` and domain checks succeed.
- [ ] Keep `NoObjectGeneratedError` (truncated JSON or schema mismatch), domain mismatches (`TicketMismatchError`), and database write errors distinguishable in both logs and UI state.
- [ ] Bind server-known identifiers directly on single-record updates instead of trusting echoed IDs, and validate membership, duplicates, and missing rows on batch responses.
- [ ] Separate transient transport retries from deterministic truncation or schema failures so `maxOutputTokens` exhaustion routes to a fallback instead of a blind retry loop.
- [ ] Evaluate classification accuracy against labeled support tickets separately—a `billing` payload can pass Zod and match `ticket.id` while still routing the customer to the wrong team.

{% linkpreview "https://ai-sdk.dev/docs/ai-sdk-core/generating-structured-data" %}

{% linkpreview "https://zod.dev/" %}
