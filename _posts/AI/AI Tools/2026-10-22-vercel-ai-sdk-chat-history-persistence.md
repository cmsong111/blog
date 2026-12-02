---
title: "Vercel AI SDK 채팅에서 서버에 저장한 마지막 완료 턴 복구하기"
description: "브라우저는 새 사용자 메시지만 보내고 서버는 저장한 이력으로 모델 요청을 구성합니다. 정상 종료, 중단, 오류, 동시 저장에서 어떤 대화가 남는지 확인합니다."
date: 2026-10-22 00:50:00 +0900
tags: [ai, storage, sse, concurrency]
alt_url: /en/posts/vercel-ai-sdk-chat-history-persistence/
---

> 채팅을 다시 열었을 때 마지막으로 완료한 질문과 답변을 복구하려면 어떤 턴을 저장할지 정해야 합니다. 이 예제는 새 사용자 메시지만 받고 서버에 보관한 기록으로 모델 문맥을 구성합니다. 중단·오류가 발생하면 마지막 완료 기록을 보존합니다.

## 서버의 대화 기록으로 다시 열기

서버는 대화 ID별로 `UIMessage[]`를 관리합니다. 메시지 ID와 `parts`를 보존하면 새 채팅 인스턴스에도 원래 ID와 본문을 초기값으로 전달할 수 있습니다. 화면에서 사용하는 저장 형식은 그대로 유지하고, 생성 직전에 `convertToModelMessages`로 모델이 받는 형식으로 변환합니다.

실습에서는 배송일을 한 번 물어보고 첫 질문과 답변을 저장합니다. 이어서 “Which day again?”을 보내면 브라우저 역할의 클라이언트는 새 메시지만 전송합니다. 서버가 첫 질문과 답변을 읽어 두 번째 질문 앞에 붙입니다. 같은 대화 ID로 새 `Chat`을 만들면 두 쌍의 질문과 답변, 총 네 메시지를 읽을 수 있습니다.

## 새 사용자 메시지만 받기

`history.mjs`의 전송 설정은 `prepareSendMessagesRequest`로 POST 본문을 구성합니다. 이 실습은 끝에 새 메시지를 추가하는 텍스트 채팅입니다. 새 채팅을 초기화할 때는 저장소에서 읽은 메시지를 `Chat` 초기값으로 전달합니다.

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

서버는 허용된 요청 키와 `user` 역할, 텍스트 조각 하나를 Zod로 확인합니다. 요청에 클라이언트의 이력 배열이 들어오거나 역할이 `assistant`이면 HTTP 400을 반환합니다. 이미 저장된 메시지 ID가 들어오면 HTTP 409를 반환합니다. 모델 문맥은 서버의 스냅샷과 검증된 새 메시지로 만들기 때문에, 테스트에서 클라이언트의 첫 메시지를 바꿔도 모델은 저장본을 받았습니다.

브라우저에서 보내는 본문은 작아지지만 모델은 여전히 이전 대화를 입력으로 받습니다. 모델에 전달하는 문맥 길이를 제한하려면 같은 입력을 그대로 보내는 이 실습과 별도로 이력 선택 기준이 필요합니다. [마지막 메시지만 보내는 공식 예제](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-message-persistence#sending-only-the-last-message)

## 완료 턴을 저장하는 조건

아래 코드를 앞의 전송 설정 뒤에 붙이면 `history.mjs`가 완성됩니다. `historyResponse`는 요청을 검증하고 `snapshot`을 읽습니다. `originalMessages`에는 저장한 `UIMessage[]` 뒤에 새 사용자 메시지를 붙입니다.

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

이 예제는 `onEnd`에서 스트림에 오류가 없었고 종료 결과가 `completed`이며 모델 종료 이유가 `stop`일 때 저장을 시도합니다. `completed`와 `length`가 함께 나온 테스트에서는 응답 한도를 만나 잘린 턴을 건너뛰었습니다. 오류 이벤트 뒤에 `stop`을 넣은 모의 스트림에서는 콜백이 `completed`와 `stop`을 함께 보고했습니다. Core의 `onError`에서 기록한 플래그가 이 턴의 저장을 막았습니다. 앱이 오류 여부를 확인할 때는 [이미 열린 UI 스트림에 도착한 오류](/posts/vercel-ai-sdk-openrouter-streaming/)까지 포함합니다.

`saveIfCurrent`는 생성 시작 시 읽은 리비전이 현재 리비전과 일치할 때만 턴을 기록합니다. 같은 리비전으로 시작한 두 스트림의 답변을 순서대로 읽으면 첫 번째만 저장됐습니다. 이 예제에서 충돌한 답변은 저장되지 않고, 이미 시작한 응답도 자동으로 HTTP 409로 바뀌지는 않습니다.

## 어떤 턴이 저장되는지 확인하기

Node.js 22에서 새 디렉터리를 만들고 위 구현을 `history.mjs`로 저장합니다. 아래 테스트는 정상 턴을 저장한 뒤, 오류 이벤트에 `stop`이 뒤따르는 모의 응답을 보냅니다. 새 `Chat`에는 첫 질문과 답변이 함께 남아야 합니다. 코드는 `history.test.mjs`로 저장합니다.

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

2026년 12월 3일에 실행한 전체 로컬 실험에서는 아래 조건도 확인했습니다. 모델 응답에는 고정한 이벤트를 사용했습니다.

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

실패 테스트는 첫 완료 턴을 저장한 상태에서 새 턴을 시작합니다. `Checking` 일부를 받은 뒤 요청 신호를 중단하거나 모델 오류를 보내도 저장소에는 첫 질문과 답변 두 메시지가 남았습니다. 이 정책에서는 실패한 턴의 질문도 함께 건너뜁니다. 사용자가 같은 질문을 다시 보낼 수 있어야 한다면 편집란 복원이나 재시도 동작을 정합니다.

## 운영에서 저장과 재연결 설계하기

- 대화 기록 읽기와 쓰기를 인증된 소유자로 제한합니다. 이력 요청과 메시지 전송에 같은 소유권 기준을 적용합니다.
- 재시작 뒤에도 복구하려면 프로세스의 `Map`을 데이터베이스로 옮깁니다. 리비전 비교와 저장을 한 연산으로 수행하고, 최신 기록을 다시 불러오는 경로에서 충돌 결과를 사용자에게 알립니다.
- 아직 진행 중인 답변을 새로고침 뒤 이어받는 기능에는 활성 스트림 저장과 재연결 경로가 필요합니다. 이 글의 테스트는 저장한 완료 턴을 새 인스턴스로 여는 경로를 다룹니다. [활성 스트림 재연결](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-resume-streams)

{% linkpreview "https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-message-persistence" %}
