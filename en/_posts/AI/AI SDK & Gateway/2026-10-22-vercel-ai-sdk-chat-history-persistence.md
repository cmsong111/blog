---
title: "Restoring completed chat turns with Vercel AI SDK"
description: "Send only the new user message, rebuild model context on the server, and test which chat turns survive completion, aborts, errors, and stale writes."
date: 2026-10-22 00:50:00 +0900
tags: [ai, storage, sse, concurrency]
alt_url: /posts/vercel-ai-sdk-chat-history-persistence/
---

> Reopening a chat should restore the last completed exchange. This AI SDK 7 example sends only the new user message and rebuilds the context from server history. An abort, stream error, or stale concurrent write leaves the previous completed exchange intact in the store.

## Restore the chat from server history—and pick a storage model

Store an array of `UIMessage` objects under each chat ID. Keeping the message IDs and `parts` intact lets a new chat instance render the exact same conversation after a reload or on another device. Store the UI format as your source of truth, and call `convertToModelMessages` right before model invocation to build the LLM input.

In the reproduction, the first user asks for a shipping date and the server saves the question and answer. When the user asks “Which day again?”, the client sends only that follow-up. The server prepends the saved question and answer before calling the model, so a new `Chat` instance loaded with the same chat ID gets all four completed messages with their original IDs.

Before building a persistence layer, compare client-only storage, server-side database persistence, and a hybrid approach against your actual requirements:

| Criterion | Client `localStorage` | Server DB persistence (source of truth) | Hybrid (client cache + server DB) |
| :--- | :--- | :--- | :--- |
| **Cross-device sync** | None (browser-scoped) | Full (restored by account/chat ID) | Full (instant cached paint, then server sync) |
| **Tamper resistance** | Low (client can edit prior turns) | **High** (server rebuilds model context) | High (writes and model calls use server state) |
| **POST payload size** | Full history sent every turn | Single new user message | Single new user message |
| **Multi-tab concurrency** | Easy to overwrite silently | Supports revision CAS and turn leases | Needs revision CAS + cross-tab reload |
| **Best fit** | Anonymous scratchpads, quick demos | Authenticated SaaS, audited workflows | Apps needing instant cold paint and offline drafts |

### When not to build server-side history persistence

If you're shipping an anonymous demo or a disposable helper where losing history on tab close is acceptable, adding a database table, ownership checks, and optimistic locking is unnecessary overhead. Client memory or `localStorage` is simpler and cheaper. Move history to the server once you need cross-device continuity, protection against client-tampered history, usage auditing, or safe multi-tab writes.

---

## Make the next POST carry one user message

The transport function below lives in `history.mjs`. `prepareSendMessagesRequest` trims the POST body down to the chat ID and the latest user message. This example appends text turns in order, and a new `Chat` instance starts from the `UIMessage[]` loaded from the server.

```javascript
import {
  convertToModelMessages,
  createUIMessageStreamResponse,
  DefaultChatTransport,
  generateId,
  streamText,
  toUIMessageStream,
} from 'ai'
import { z } from 'zod'

export function historyTransport(fetch) {
  return new DefaultChatTransport({
    api: '/api/chat',
    fetch,
    prepareSendMessagesRequest({ id, messages }) {
      return { body: { id, message: messages.at(-1) } }
    },
  })
}
```

On the server, Zod (`z.strictObject`) validates the exact request keys (`id`, `message`), the `user` role, and the single text part. Extra client history or an `assistant` role returns HTTP 400, and a message ID the server has already stored returns HTTP 409. Even when the test mutates the earlier question in client memory before submitting the follow-up, the model still receives the original question because the server builds context from its own snapshot.

Keep one cost boundary in mind: sending only the last message shrinks the browser-to-server HTTP payload, not the prompt sent to the LLM. As a thread grows, the server still passes the entire stored history unless you add a separate sliding window, token-budget truncation, or summary compaction step before `convertToModelMessages`. Keep the full immutable transcript in your database for UI scrollback and trim only the slice bound for the model. When trimming, drop complete user-assistant turn pairs—and keep any tool-call and tool-result pairs together—so the trimmed slice remains a valid message sequence for the provider. [The official last-message example](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-message-persistence#sending-only-the-last-message)

---

## Save a turn only after a clean completion

Append this block to the transport setup to complete `history.mjs`. The route validates the request, loads a history snapshot, and appends the new user message to build `originalMessages` for both the model call and the UI stream.

```javascript
const submitSchema = z.strictObject({
  id: z.string().min(1).max(128),
  message: z.strictObject({
    id: z.string().min(1).max(128),
    role: z.literal('user'),
    parts: z.array(z.object({
      type: z.literal('text'),
      text: z.string().trim().min(1).max(4_000),
    })).length(1),
  }),
})

export function createHistoryStore() {
  const chats = new Map()

  function load(id) {
    return structuredClone(chats.get(id) ?? { revision: 0, messages: [] })
  }

  function saveIfCurrent(id, revision, messages) {
    if ((chats.get(id)?.revision ?? 0) !== revision) return false
    chats.set(id, { revision: revision + 1, messages: structuredClone(messages) })
    return true
  }

  return { load, saveIfCurrent }
}

export async function historyResponse({ request, store, model, onOutcome }) {
  const parsed = submitSchema.safeParse(await request.json().catch(() => undefined))
  if (!parsed.success) return new Response('Invalid user message.', { status: 400 })

  const { id, message } = parsed.data
  const snapshot = store.load(id)
  if (snapshot.messages.some(previous => previous.id === message.id)) {
    return new Response('Message ID already exists.', { status: 409 })
  }

  const originalMessages = [...snapshot.messages, message]
  let streamErrored = false
  const { stream } = streamText({
    model,
    messages: await convertToModelMessages(originalMessages),
    abortSignal: request.signal,
    maxRetries: 0,
    onError() {
      streamErrored = true
    },
  })

  return createUIMessageStreamResponse({
    stream: toUIMessageStream({
      stream,
      originalMessages,
      generateMessageId: generateId,
      onError: () => 'The reply could not be completed.',
      onEnd({ messages, outcome, finishReason, isAborted, isCancelled }) {
        const saved = !streamErrored &&
          outcome.status === 'completed' &&
          finishReason === 'stop' &&
          store.saveIfCurrent(id, snapshot.revision, messages)
        onOutcome?.({ status: outcome.status, finishReason, isAborted, isCancelled, streamErrored, saved })
      },
    }),
  })
}
```

The save gate inside `onEnd` requires three conditions at once:

1. No stream error occurred (`!streamErrored`)
2. The stream completed cleanly (`outcome.status === 'completed'`)
3. The model finished naturally (`finishReason === 'stop'`)

A reply that hits its token ceiling can still report `completed` with `finishReason: 'length'`, so the policy skips saving that truncated turn. Another test injects a synthetic error chunk followed by a normal `stop`; the callback still reports `completed` and `stop`, so the `streamErrored` flag recorded in Core's `onError` callback blocks the write. Because a [UI stream can carry an error after it begins](/en/posts/vercel-ai-sdk-openrouter-streaming/) even after HTTP 200 headers are flushed, tracking both Core errors and final finish reasons is essential.

`saveIfCurrent` adds optimistic concurrency control by comparing the revision read at request start against the store's current revision. When two streams start from the same revision and finish sequentially, the first advances the revision and commits, while the second sees a stale revision and skips overwriting it.

---

## Verify which turn stays saved

In a new directory with Node.js 22, save the implementation above as `history.mjs`. The test below (`history.test.mjs`) commits one valid turn and then streams a mock error followed by `stop`, confirming that a fresh `Chat` still restores only the first question and answer.

```javascript
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { Chat } from '@ai-sdk/react'
import { simulateReadableStream } from 'ai'
import { MockLanguageModelV4 } from 'ai/test'
import { createHistoryStore, historyResponse } from './history.mjs'

test('an error followed by stop preserves the last saved turn', async () => {
  const id = 'chat-42'
  const store = createHistoryStore()
  const outcomes = []

  for (const fails of [false, true]) {
    const chunks = [
      { type: 'text-start', id: 'text-1' },
      { type: 'text-delta', id: 'text-1', delta: fails ? 'Checking' : 'It ships Friday.' },
      { type: 'text-end', id: 'text-1' },
    ]
    if (fails) chunks.push({ type: 'error', error: new Error('fixture failure') })
    chunks.push({
      type: 'finish',
      finishReason: { unified: 'stop', raw: 'stop' },
      usage: { inputTokens: {}, outputTokens: {} },
    })
    const model = new MockLanguageModelV4({
      doStream: async () => ({ stream: simulateReadableStream({ chunks }) }),
    })
    const request = new Request('https://app.example/api/chat', {
      method: 'POST',
      body: JSON.stringify({
        id,
        message: {
          id: fails ? 'user-fail' : 'user-first',
          role: 'user',
          parts: [{ type: 'text', text: fails ? 'Check again' : 'When does it ship?' }],
        },
      }),
    })
    const response = await historyResponse({
      request, model, store, onOutcome: outcome => outcomes.push(outcome),
    })
    const body = await response.text()
    if (fails) assert.match(body, /"type":"error"/)
  }

  assert.deepEqual(outcomes.map(outcome => outcome.saved), [true, false])
  assert.equal(outcomes.at(-1).finishReason, 'stop')
  const restored = new Chat({ id, messages: store.load(id).messages })
  const restoredText = restored.messages.map(message =>
    message.parts.find(part => part.type === 'text').text,
  )
  assert.deepEqual(restoredText, [
    'When does it ship?', 'It ships Friday.',
  ])
})
```

```bash
npm init -y
npm install --save-exact ai@7.0.187 @ai-sdk/react@4.0.192 zod@4.6.7
node --test history.test.mjs
```

The full local experiment on December 3, 2026 exercised eight cases using fixed stream events:

```text
POST keys=id,message · model roles=user,assistant,user · restored messages=4
status=completed · finish=stop · saved=true
assistant role=400 · extra history=400 · duplicate ID=409 · model calls=0
status=aborted · finish=undefined · saved=false · restored messages=2
status=completed · finish=error · streamErrored=true · saved=false · restored messages=2
status=completed · finish=stop · streamErrored=true · saved=false · restored messages=2
status=completed · finish=length · saved=false · restored messages=2
same starting revision · saved=true,false · restored first result
```

In each failure test, the first completed exchange is already saved before the failing turn begins. Whether the client aborts after receiving `Checking` or the model emits an error or hits `length`, the store keeps the original two messages. Because this policy also drops the unfinished turn's user prompt from persisted history, restore the draft in the input box or offer an explicit retry action so users don't lose what they typed. When retrying, generate a fresh client message ID or reuse the same ID intentionally so your HTTP 409 duplicate-ID guard behaves predictably.

---

## Production pitfalls and persistence checklist

Moving from an in-memory `Map` to a shared production database introduces two operational edge cases you should handle up front.

> Because `saveIfCurrent` checks the revision inside `onEnd`, two browser tabs submitting from the same revision will both invoke the model and consume tokens before the slower write is silently skipped. You cannot retroactively turn an already-open HTTP 200 stream into an HTTP 409 response—so if you need strict single-flight turns, acquire a per-chat active-turn lease before calling `streamText`, or surface a conflict notice and reload the newer revision once the stream closes.
{: .prompt-warning }

Before shipping server-side chat persistence, verify these five items:

- [ ] Enforce the same authenticated ownership check on both history reads (`GET`) and message submissions (`POST`) so callers can never read or append to another user's `chatId`.
- [ ] Replace the in-memory `Map` with durable storage that checks the revision and writes the next turn atomically (for example, `UPDATE ... WHERE id = ? AND revision = ?`).
- [ ] Handle multi-tab revision conflicts explicitly by notifying the stale tab and reloading the latest server transcript instead of letting unsaved replies look committed.
- [ ] Keep the full `UIMessage[]` transcript in storage for UI history while trimming or summarizing older turns against a token budget before calling `convertToModelMessages`.
- [ ] If users must reconnect to an in-flight reply after a page reload, add active-stream storage and a dedicated [stream resumption route](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-resume-streams) alongside completed-turn persistence.

{% linkpreview "https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-message-persistence" %}

{% linkpreview "https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-resume-streams" %}
