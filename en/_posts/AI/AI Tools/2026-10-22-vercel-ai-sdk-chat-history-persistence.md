---
title: "Restoring completed chat turns with Vercel AI SDK"
description: "Send only the new user message, rebuild model context on the server, and test which chat turns survive completion, aborts, errors, and stale writes."
date: 2026-10-22 00:50:00 +0900
tags: [ai, storage, sse, concurrency]
alt_url: /posts/vercel-ai-sdk-chat-history-persistence/
---

> Reopening a chat should restore the last completed exchange. This AI SDK 7 example sends only the new user message and rebuilds the context from server history. An abort or error leaves the previous completed exchange in the store.

## Restore the chat from server history

Store an array of `UIMessage` objects under each chat ID. Keep the message IDs and parts so a new chat instance can show the same conversation. When the user asks a follow-up, use `convertToModelMessages` to derive the model input from the stored UI messages and the new user message.

In the reproduction, the first user asks for a shipping date. The server saves the question and answer. When the user asks “Which day again?”, the client sends only that follow-up. The server puts the saved question and answer before it. A new `Chat` instance loaded with the same chat ID gets all four completed messages with their stored IDs.

## Make the next POST carry one user message

The transport function below lives in `history.mjs`. `prepareSendMessagesRequest` customizes the POST body. The example appends text turns in order. To initialize a new chat instance, pass the messages loaded from the server as its starting state.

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

On the server, Zod checks the request keys, the `user` role, and the single text part. Extra client history or an `assistant` role returns HTTP 400. A message ID the server has already stored returns HTTP 409. The test changes the earlier question in client memory before submitting the follow-up. The model still receives the original question because the server loads its own record.

This reduces the browser request body. The model still receives the previous conversation. If you need to limit its context, choose which messages to send in a separate step. [The official last-message example](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-message-persistence#sending-only-the-last-message)

## Save a turn after a successful completion

Append this block to the transport setup to complete `history.mjs`. The route first validates the request and loads a history snapshot. `originalMessages` holds the stored `UIMessage[]` plus the new user message. The model request and the UI stream both use that sequence.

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

The save policy requires an error-free stream, a `completed` outcome, and the `stop` finish reason. A reply that reaches its generation limit can also report `completed` with `length`. The local test leaves that turn out of saved history. Another test sends a synthetic error chunk followed by a normal stop. The callback reports both `completed` and `stop`, so the flag recorded in the Core `onError` callback prevents that write. The [UI stream can carry an error after it begins](/en/posts/vercel-ai-sdk-openrouter-streaming/), even though its HTTP response started successfully.

The final store check compares the revision read at the beginning of the request with the current revision. It saves only if the two match. In the test, two streams start from the same revision and are read in sequence. The first saved response advances the revision. The store skips the second response because its revision is stale. That decision happens after the stream starts. The app needs a way to tell the user about the conflict if they can send turns from multiple tabs.

## Verify which turn stays saved

In a new directory, use Node.js 22 and save the implementation above as `history.mjs`. This test saves a normal turn and then sends a mock error followed by `stop`. A new `Chat` should still have the first question and answer. Save it as `history.test.mjs`.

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

The full local experiment on December 3, 2026 produced the results below. Each case feeds fixed events to the SDK.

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

The abort test receives `Checking` before aborting the request signal. The error cases also emit that partial text. In each case the store still contains the original question and answer. Under this policy, the unfinished turn's question is also skipped. If users need to try it again, decide how to restore the draft or give them a retry action.

## Choose how far restoration should go

- Scope history reads and writes to the authenticated owner. Apply the same ownership rule when loading a chat and accepting a message.
- Use durable storage for history across restarts. Compare the revision and write the next turn in one operation. Decide how to communicate a stale turn and reload the newer record.
- To reconnect to an active generation after a browser reload, add storage for the active stream and a reconnection route. The local test covers opening a new chat instance with completed history. [Resuming streams](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-resume-streams)

{% linkpreview "https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-message-persistence" %}
