---
title: "Debugging empty HTTP 200 chat replies in Vercel AI SDK"
description: "Reproduce empty replies, raw SSE in chat, and late stream errors. Match the AI SDK 7 transport to the body your server actually sends."
date: 2026-10-13 00:00:00 +0900
tags: [ai, llm, sse, troubleshooting]
alt_url: /posts/vercel-ai-sdk-openrouter-streaming/
---

> A chat request can return HTTP 200 and leave the conversation blank. In AI SDK 7, the default transport returned to `ready` with no assistant text when the local test fed it a plain-text response.

## Start with the response body

Open the app's `/api/chat` request in the browser's Network panel. Check the response headers and the first part of the body together. An AI SDK UI message stream sets `Content-Type: text/event-stream` and `x-vercel-ai-ui-message-stream: v1`. The text travels in JSON events on `data:` lines. In a plain-text stream, the body carries the characters you want the user to read.

There are two connections to inspect. The server connects to the model provider and then your app sends its own response to the chat client. The app can serialize the same model output into either format. Looking at the provider's response tells you what entered your backend. Looking at `/api/chat` tells you what the client will try to decode.

This matters when you keep a backend written in another language. An endpoint such as the one in [my Spring AI SSE example](/en/posts/spring-ai-gemini-streaming-chat-sse/) can stream text as soon as it receives it. To use it with the default AI SDK transport, check how the events on the wire map to the SDK's message protocol.

## Match the parser to the stream

`DefaultChatTransport` reads SSE frames and validates the JSON inside each event as a UI message chunk. The message processor opens a text part on `text-start` and appends each `text-delta` to the part with the same ID. Other event types update tool calls, tool results, and custom data. Plain characters can go through the SSE parser without yielding a single usable event. [Default transport in AI SDK 7.0.187](https://github.com/vercel/ai/blob/2052b77ab22e6a6f86389752557e260db939d152/packages/ai/src/ui/default-chat-transport.ts)

`TextStreamChatTransport` decodes the bytes as text and turns that text into assistant message parts. If it receives an SSE body, the `data:` prefix and JSON become text too. The transport you configure is the parser you get. Changing the response's content type alone leaves the same bytes and the same parser.

All four local cases returned HTTP 200. Keeping the model output fixed made it possible to compare what each pairing produced.

| Server response | Client transport | Observed chat result |
| --- | --- | --- |
| UI message SSE | `DefaultChatTransport` | `Ready to ship.` |
| Plain text | `TextStreamChatTransport` | `Ready to ship.` |
| Plain text | `DefaultChatTransport` | `ready` with empty assistant text |
| UI message SSE | `TextStreamChatTransport` | `ready` with raw `data:` lines in the reply |

## Return either format from the same generation path

This is `transport.mjs`. The prompt is fixed and both branches start with `streamText`. The format changes at the response boundary. The test injects a `fetch` function that passes the server's Web `Response` to the actual SDK transport. In a React app, return the response from the `/api/chat` route and pass the corresponding `transport` to `useChat`.

```javascript
import {
  createTextStreamResponse,
  createUIMessageStreamResponse,
  DefaultChatTransport,
  streamText,
  TextStreamChatTransport,
  toTextStream,
  toUIMessageStream,
} from 'ai'

export function chatResponse({ model, format }) {
  const { stream } = streamText({
    model,
    prompt: 'Is the package ready?',
    maxRetries: 0,
    onError: () => {},
  })

  if (format === 'text') {
    return createTextStreamResponse({ stream: toTextStream({ stream }) })
  }

  return createUIMessageStreamResponse({
    stream: toUIMessageStream({
      stream,
      onError: () => 'The reply could not be completed.',
    }),
  })
}

export function chatTransport({ format, fetch }) {
  const Transport = format === 'text' ? TextStreamChatTransport : DefaultChatTransport
  return new Transport({ api: '/api/chat', fetch })
}
```

A chat that only appends reply text can use the plain-text pair. A chat that renders tool state or custom data needs those events in its response. You can preserve that information by keeping the UI message stream all the way to the client.

The example leaves the Core `onError` callback empty and uses the UI stream callback to supply a public message. In a deployed app, record the underlying error on the server so you can trace it. Send a short message that is safe for the user to read through the UI stream.

## Reproduce the plain-text mismatch

In a new directory, use Node.js 22 and save the implementation above as `transport.mjs`. This test connects both transports to the same plain-text response and checks which one displays the reply. Save it as `transport.test.mjs`.

```javascript
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { Chat } from '@ai-sdk/react'
import { chatTransport } from './transport.mjs'

test('plain text needs the text transport', async () => {
  for (const [format, expected] of [['ui', ''], ['text', 'Ready to ship.']]) {
    const response = new Response('Ready to ship.')
    const chat = new Chat({
      transport: chatTransport({ format, fetch: async () => response }),
    })

    await chat.sendMessage({ text: 'Is the package ready?' })

    const reply = chat.messages.find(message => message.role === 'assistant')
    assert.equal(response.status, 200)
    assert.equal(chat.status, 'ready')
    assert.equal(reply?.parts.find(part => part.type === 'text')?.text ?? '', expected)
  }
})
```

```bash
npm init -y
npm install --save-exact ai@7.0.187 @ai-sdk/react@4.0.192
node --test transport.test.mjs
```

The full local experiment on December 3, 2026 produced the results below. Each case feeds fixed events to the SDK.

```text
HTTP 200 · v1 · ready · Ready to ship.
HTTP 200 · no UI protocol header · ready · Ready to ship.
HTTP 200 · ready · empty assistant text
HTTP 200 · ready · data: {"type":"text-delta","id":"text-1","delta":"Ready"}
HTTP 200 · error · Checking · The reply could not be completed.
```

The fifth case emits `Checking` before the simulated model failure. The response retains its HTTP 200 status and the UI stream carries the error. The chat enters `error` and keeps the text that already arrived. In the plain-text mismatch case, the empty reply ended with `ready`. Looking at both the body and chat state separates these two symptoms.

## Trace a failing request in the app

1. Read the header and the first `data:` event together. For SSE, inspect the JSON event type and text part ID. A generic SSE endpoint can send the same content type.
2. When the reply is blank, check for plain text entering the default transport. When the reply shows `data:` lines, check for UI SSE entering the text transport.
3. When a reply starts and then stalls, look for an `error` event and check the chat's error state. The HTTP status reflects the start of the response.
4. When all the events arrive in a batch only after deployment, compare when the server emits each chunk and when the browser receives it. The reproduction passes responses within one process. To diagnose proxy buffering or provider timing, measure those boundaries in your deployment.

{% linkpreview "https://ai-sdk.dev/docs/ai-sdk-ui/stream-protocol" %}
