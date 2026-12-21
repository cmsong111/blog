---
title: "Vercel AI SDK 채팅에서 서버에 저장한 마지막 완료 턴 복구하기"
description: "브라우저는 새 사용자 메시지만 보내고 서버는 저장한 이력으로 모델 요청을 구성합니다. 정상 종료, 중단, 오류, 동시 저장에서 어떤 대화가 남는지 확인합니다."
date: 2026-10-22 00:50:00 +0900
tags: [ai, storage, sse, concurrency]
alt_url: /en/posts/vercel-ai-sdk-chat-history-persistence/
---

> 채팅을 다시 열었을 때 마지막으로 완료한 질문과 답변을 복구하려면 어떤 턴을 저장할지 경계를 정해야 합니다. 이 예제는 브라우저가 새 사용자 메시지만 보내고 서버가 저장해 둔 이력으로 모델 문맥을 재구성하며, 중단·오류·동시 저장 충돌 시 마지막 완료 턴을 보존합니다.

## 1. 서버의 대화 기록으로 복구하는 구조와 저장 전략 비교

서버는 대화 ID별로 `UIMessage[]`를 관리합니다. 메시지 ID와 `parts` 배열을 그대로 저장해 두면 사용자가 페이지를 새로고침하거나 새 기기에서 채팅을 열 때도 원래 ID와 본문을 그대로 `Chat` 초기값으로 넘길 수 있습니다. 화면 표현 형식은 저장소 기준으로 유지하고, 모델을 호출하기 직전에만 `convertToModelMessages`로 모델 입력 형식으로 변환합니다.

실습에서는 배송일을 한 번 물어보고 첫 질문과 답변을 저장합니다. 이어서 “Which day again?”을 보내면 브라우저 역할의 클라이언트는 새 메시지만 전송합니다. 서버가 첫 질문과 답변을 읽어 두 번째 질문 앞에 붙이므로, 같은 대화 ID로 새 `Chat`을 열면 두 쌍의 질문과 답변(총 네 메시지)을 그대로 복구할 수 있습니다.

채팅 이력을 어디에 둘지는 서비스 성격에 따라 다릅니다. 클라이언트 `localStorage`, 서버 DB 영속화, 하이브리드 방식을 실무 기준으로 비교하면 다음과 같습니다.

| 비교 항목 | 클라이언트 `localStorage` | 서버 DB 영속화 (단일 진실 공급원) | 하이브리드 (클라이언트 캐시 + 서버 DB) |
| :--- | :--- | :--- | :--- |
| **기기 간 동기화** | 불가 (브라우저별 격리) | 가능 (계정 기준 즉시 복구) | 가능 (초기 렌더 캐시 후 서버 동기화) |
| **이력 변조 방지** | 취약 (요청 전 과거 대화 수정 가능) | **높음** (서버 저장본으로 문맥 재구성) | 높음 (쓰기·모델 호출은 서버 기준) |
| **요청 페이로드 크기** | 매 턴 전체 이력 재전송 | 새 사용자 메시지 1건만 전송 | 새 사용자 메시지 1건만 전송 |
| **다중 탭·동시성 제어** | 덮어쓰기 충돌 발생 쉬움 | 리비전 비교(`CAS`)·턴 잠금 적용 가능 | 리비전 비교 + 탭 간 재조회 동기화 필요 |
| **적합한 사용처** | 비로그인 일회성 도구, 프로토타입 | 로그인 기반 SaaS, 감사·보안 필요 채팅 | 오프라인 초안 보존·즉시 초기 표시가 필요한 앱 |

### 언제 서버 영속화를 생략해도 되는가

로그인 없이 잠시 써보는 공개 데모나 브라우저를 닫으면 사라져도 무방한 일회성 도우미에 서버 DB와 인증 계층을 붙이면 운영 부담만 커집니다. 이런 경우에는 클라이언트 메모리나 `localStorage`만으로 충분합니다. 반대로 기기 간 이어보기, 과거 이력 변조 차단, 사용량 감사, 다중 탭 동시성 제어가 필요하다면 서버 저장본을 단일 진실 공급원으로 두어야 합니다.

---

## 2. 새 사용자 메시지만 전송하고 서버에서 검증하기

`history.mjs`의 전송 설정은 `prepareSendMessagesRequest`로 POST 본문을 새 사용자 메시지 한 건으로 줄입니다. 이 실습은 끝에 새 메시지를 이어 붙이는 텍스트 채팅을 전제로 하며, 새 채팅 인스턴스를 초기화할 때는 서버 저장소에서 읽은 `UIMessage[]`를 초기값으로 전달합니다.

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

서버는 허용된 요청 키(`id`, `message`), `user` 역할, 단일 텍스트 조각을 Zod `z.strictObject`로 검증합니다. 클라이언트가 이력 배열을 임의로 끼워 넣거나 역할에 `assistant`를 보내면 HTTP 400을 반환하고, 이미 저장된 메시지 ID를 재전송하면 HTTP 409로 거절합니다. 모델 문맥은 서버 스냅샷과 검증된 새 메시지로만 조립하므로, 테스트에서 클라이언트 메모리의 첫 질문을 변조해 보내도 모델은 서버가 보관한 원본 질문을 받습니다.

브라우저가 보내는 POST 본문은 작아지지만, 모델이 입력으로 받는 문맥 길이는 대화가 길어질수록 계속 늘어납니다. 긴 대화에서 컨텍스트 윈도우 한도와 토큰 비용을 관리하려면 저장소에는 전체 `UIMessage[]`를 보존하되, `convertToModelMessages` 직전에 최근 N턴 슬라이딩 윈도우나 토큰 예산 기반 트리밍·요약 계층을 별도로 두어야 합니다. 트리밍할 때는 `user`와 `assistant` 턴을 쌍 단위로 잘라내고 도구 호출·결과 쌍이 분리되지 않도록 묶어 유지해야 프로바이더의 메시지 순서 제약에 걸리지 않습니다. [마지막 메시지만 보내는 공식 예제](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-message-persistence#sending-only-the-last-message)

---

## 3. 완료 턴을 저장하는 조건과 리비전 충돌 제어

아래 코드를 앞의 전송 설정 뒤에 붙이면 `history.mjs`가 완성됩니다. `historyResponse`는 요청을 검증하고 현재 `snapshot`을 읽은 뒤, 저장된 `UIMessage[]` 뒤에 새 사용자 메시지를 붙여 `originalMessages`를 구성합니다.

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

이 정책은 `onEnd`에서 세 조건을 모두 만족할 때만 저장을 시도합니다.

1. 스트림 도중 오류가 없었음 (`!streamErrored`)
2. 스트림 종료 상태가 정상 완료임 (`outcome.status === 'completed'`)
3. 모델 종료 이유가 정상 종료임 (`finishReason === 'stop'`)

토큰 한도에 걸려 잘린 응답은 `completed`와 `length`를 함께 보고하므로 이 조건에서 저장을 건너뜁니다. 오류 이벤트 뒤에 `stop`을 넣은 모의 스트림에서는 콜백이 `completed`와 `stop`을 함께 보고했지만, Core의 `onError`에서 기록한 `streamErrored` 플래그가 저장을 막았습니다. HTTP 응답 헤더가 200으로 먼저 열린 뒤에도 스트림 중간에 오류가 도착할 수 있으므로 [이미 열린 UI 스트림에 도착한 오류](/posts/vercel-ai-sdk-openrouter-streaming/)까지 반드시 함께 확인해야 합니다.

`saveIfCurrent`는 생성 시작 시 읽은 리비전과 저장 시점의 현재 리비전이 일치할 때만 턴을 기록하는 낙관적 동시성 제어(Optimistic Concurrency Control)입니다. 같은 리비전으로 시작한 두 스트림을 순서대로 읽으면 첫 번째 완료 턴만 리비전을 올리며 저장되고, 두 번째 스트림은 오래된 리비전으로 판정되어 덮어쓰기를 건너뜁니다.

---

## 4. 어떤 턴이 저장되는지 로컬 테스트로 검증하기

Node.js 22에서 새 디렉터리를 만들고 위 구현을 `history.mjs`로 저장합니다. 아래 테스트(`history.test.mjs`)는 정상 턴을 저장한 뒤, 오류 이벤트 뒤에 `stop`이 따라오는 모의 응답을 보냈을 때 새 `Chat`에 첫 질문과 답변만 보존되는지 확인합니다.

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

2026년 12월 3일에 실행한 전체 로컬 실험에서는 여덟 가지 시나리오를 확인했습니다. 모델 응답에는 고정한 이벤트를 사용했습니다.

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

실패 테스트는 첫 완료 턴을 저장한 상태에서 새 턴을 시작합니다. `Checking` 일부를 받은 뒤 요청 신호를 중단하거나 모델 오류를 보내도 저장소에는 첫 질문과 답변 두 메시지가 그대로 남았습니다. 이 정책에서는 실패한 턴의 사용자 질문도 함께 건너뛰므로, 사용자가 같은 질문을 쉽게 다시 보낼 수 있게 입력란 초안을 복원하거나 재시도 버튼을 두는 UX 설계가 뒤따라야 합니다. 재시도 시에는 새 메시지 ID를 발급하거나 동일 ID 재사용 정책을 명확히 정해 HTTP 409 중복 ID 검사가 의도대로 동작하게 맞춥니다.

---

## 5. 운영 함정과 프로덕션 적용 체크리스트

로컬 인메모리 저장소를 프로덕션 DB로 옮길 때는 동시 탭 충돌과 긴 히스토리 관리에서 발생하는 두 가지 함정을 먼저 짚어야 합니다.

> `saveIfCurrent`는 스트림이 끝난 시점(`onEnd`)에 리비전을 검사하므로, 두 탭이 같은 리비전에서 동시에 질문을 보내면 두 번째 탭도 LLM 토큰을 끝까지 소비한 뒤 저장 단계에서 조용히 탈락합니다. 이미 HTTP 200 스트림이 시작된 뒤에는 자동으로 HTTP 409로 바꿀 수 없으므로, 멀티 탭 중복 생성을 막으려면 `streamText` 호출 전에 대화별 활성 턴 잠금(lease)을 걸거나 스트림 종료 후 최신 리비전을 다시 불러와 충돌을 UI에 알려야 합니다.
{: .prompt-warning }

운영 환경에 채팅 이력 영속화를 적용하기 전에 아래 항목을 점검합니다.

- [ ] 대화 이력 조회(`GET`)와 메시지 전송(`POST`) 모두에 동일한 인증·소유권 검사를 적용해 타인의 `chatId` 접근을 차단했는가?
- [ ] 프로세스 메모리 `Map` 대신 영속 DB에서 리비전 비교와 턴 저장을 단일 원자적 연산(`UPDATE ... WHERE id = ? AND revision = ?`)으로 처리하는가?
- [ ] 동시 탭 충돌 시 사용자가 저장되지 않은 답변을 저장된 것으로 오해하지 않도록 충돌 안내와 최신 이력 재조회 경로를 마련했는가?
- [ ] DB에는 전체 `UIMessage[]`를 보존하되, 모델 요청 직전에는 토큰 예산에 맞춰 과거 턴을 트리밍하거나 요약하는 경계를 분리했는가?
- [ ] 새로고침 중에도 진행 중인 답변을 끊기지 않고 이어받아야 한다면 완료 턴 저장 외에 [활성 스트림 재연결](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-resume-streams) 경로를 별도로 설계했는가?

{% linkpreview "https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-message-persistence" %}

{% linkpreview "https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-resume-streams" %}
