---
title: "Vercel AI SDK에서 HTTP 200인데 채팅 응답이 비는 문제 진단하기"
description: "HTTP 200 뒤 채팅 응답이 비거나 SSE 원문이 보일 때 확인할 지점을 정리합니다. Vercel AI SDK 7에서 평문과 UI 메시지의 네 가지 조합, 스트림 도중 오류를 재현합니다."
date: 2026-10-13 00:00:00 +0900
tags: [ai, llm, sse, troubleshooting]
alt_url: /en/posts/vercel-ai-sdk-openrouter-streaming/
---

> 채팅 요청이 HTTP 200으로 끝났는데 답변이 비어 있다면 응답 본문과 클라이언트의 전송 구현부터 비교합니다. Vercel AI SDK 7의 기본 전송에 평문을 넣었더니 이번 테스트에서는 상태가 `ready`로 돌아왔고 답변 텍스트는 비어 있었습니다.

> Node.js 22, `ai@7.0.187`, `@ai-sdk/react@4.0.192` 환경에서 재현했습니다.
{: .prompt-info }

## 응답 본문부터 확인하기

개발자 도구의 Network에서 앱의 `/api/chat` 요청을 열고 응답 헤더와 본문을 함께 봅니다. AI SDK UI 메시지 프로토콜은 `Content-Type: text/event-stream`에 `x-vercel-ai-ui-message-stream: v1`을 붙이고, 답변 텍스트를 `data:` 행의 JSON 이벤트로 보냅니다. 평문 응답의 본문에는 답변을 구성하는 문자열이 직접 들어옵니다.

서버에서 모델을 연결하는 코드와 브라우저에서 앱의 응답을 읽는 코드는 다른 구간에 있습니다. 같은 모델 응답도 앱이 어느 형식으로 변환하느냐에 따라 브라우저에 다른 바이트로 도착합니다. 따라서 모델 요청의 성공 여부를 확인한 뒤에도 앱의 응답 형식은 별도로 대조해야 합니다. 특히 OpenRouter 같은 게이트웨이를 거쳐 업스트림 모델을 호출할 때는 게이트웨이와 앱 서버 사이의 스트림 규격과 앱 서버와 브라우저 사이의 UI 프로토콜을 분리해서 봐야 합니다. 다른 언어로 작성한 백엔드도 같은 경계에 놓입니다. [Spring AI에서 SSE로 답변을 보내는 예제](/posts/spring-ai-gemini-streaming-chat-sse/)를 AI SDK 클라이언트에 붙인다면 서버가 보내는 이벤트의 규격부터 확인합니다.

## 기본 전송과 평문 전송의 차이

`DefaultChatTransport`는 수신 바이트를 SSE로 읽고 각 `data:`의 JSON을 UI 메시지 조각으로 검사합니다. 메시지 처리기는 `text-start`로 시작된 조각에 같은 ID의 `text-delta`를 붙입니다. 도구 호출과 결과처럼 텍스트 외의 조각도 각 이벤트 유형에 맞게 처리합니다. 본문이 일반 문자열이면 이 경로에서 인식할 `data:` 이벤트가 없을 수 있습니다. [AI SDK 7.0.187의 기본 전송 구현](https://github.com/vercel/ai/blob/2052b77ab22e6a6f86389752557e260db939d152/packages/ai/src/ui/default-chat-transport.ts)

`TextStreamChatTransport`는 본문에서 디코딩한 문자열을 텍스트 조각으로 만듭니다. SSE를 여기에 보내면 `data:` 접두사와 JSON까지 답변에 들어갑니다. 서버가 바이트를 보내는 방식과 클라이언트가 의미를 부여하는 방식이 맞아야 합니다. `Content-Type`을 바꾸는 것만으로 본문이 바뀌거나 클라이언트가 다른 전송을 선택하지 않습니다.

| 앱의 응답 | 클라이언트 전송 | HTTP 200 뒤 관찰한 결과 |
| --- | --- | --- |
| UI 메시지 SSE | `DefaultChatTransport` | `Ready to ship.` |
| 평문 | `TextStreamChatTransport` | `Ready to ship.` |
| 평문 | `DefaultChatTransport` | `ready`, 빈 답변 |
| UI 메시지 SSE | `TextStreamChatTransport` | `ready`, `data:`와 JSON이 그대로 표시됨 |

### 평문 스트림과 UI 메시지 스트림, 언제 쓰지 말아야 하는가

두 전송 방식은 단순히 헤더 차이만 있는 것이 아니라 클라이언트가 다룰 수 있는 상태의 범위를 결정합니다.

- **UI 메시지 SSE(`DefaultChatTransport`)를 쓰지 말아야 하는 경우**: 단순 요약이나 번역처럼 순수 텍스트만 흘려보내면 끝나는 경량 엔드포인트, 또는 AI SDK 클라이언트가 아닌 범용 `fetch`/`curl` 소비자가 직접 응답 본문을 읽어야 하는 공개 API에는 UI 메시지 프로토콜이 불필요한 JSON 프레이밍 오버헤드와 파싱 결합도를 만듭니다.
- **평문 스트림(`TextStreamChatTransport`)을 쓰지 말아야 하는 경우**: 도구 호출 진행 상태, 구조화된 카드 데이터, 스트림 도중 발생한 오류를 `Chat`의 `error` 상태로 분리해 표현해야 하는 대화형 제품에는 평문 스트림이 맞지 않습니다. 평문 경로에는 이벤트 타입 경계가 없으므로 오류 문구마저 일반 답변 텍스트와 섞여 버립니다.
- **게이트웨이(OpenRouter 등) 경유를 피해야 하는 경우**: 단일 벤더의 전용 기능(예: 공급자별 프롬프트 캐싱 헤더나 특정 리전 데이터 상주 규제)이 핵심이거나, 추가 네트워크 홉으로 인한 첫 토큰 지연(TTFT) 증가와 장애 지점 확대를 감당하기 어려운 저지연 워크로드라면 게이트웨이를 거치지 않고 공급자 SDK로 직접 연결하는 편이 낫습니다.

## 같은 생성 스트림을 두 형식으로 반환하기

아래는 `transport.mjs`입니다. 고정 질문으로 시작한 동일한 생성 경로에서 서버 출력 형식만 바꿉니다. 테스트는 `fetch`를 주입해 서버가 만든 Web `Response`를 실제 SDK 전송에 전달합니다. 배포 앱에서는 `/api/chat` 라우트가 응답을 반환하고 `useChat`에 대응하는 `transport`를 넘깁니다.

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

평문 경로는 답변 텍스트만 이어 붙이면 되는 UI에 맞습니다. 도구 상태나 사용자 정의 데이터까지 갱신하려면 서버가 UI 메시지 SSE를 만들도록 구성합니다. 실습에서 Core 쪽 `onError`는 빈 콜백으로 두었고 UI 쪽 `onError`가 공개 문구를 반환합니다. 운영에서는 원인을 조사할 수 있는 서버 기록을 Core 쪽에 남기고 UI에는 공개 가능한 문구를 보냅니다.

## 평문과 클라이언트 전송의 불일치 재현하기

Node.js 22에서 새 디렉터리를 만들고 위 구현을 `transport.mjs`로 저장합니다. 아래 테스트는 같은 평문 응답을 두 전송에 연결해 빈 답변이 나오는 경우를 확인합니다. 코드는 `transport.test.mjs`로 저장합니다.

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

2026년 12월 3일에 실행한 전체 로컬 실험에서는 아래 조건도 확인했습니다. 모델 응답에는 고정한 이벤트를 사용했습니다.

```text
HTTP 200 · v1 · ready · Ready to ship.
HTTP 200 · no UI protocol header · ready · Ready to ship.
HTTP 200 · ready · empty assistant text
HTTP 200 · ready · data: {"type":"text-delta","id":"text-1","delta":"Ready"}
HTTP 200 · error · Checking · The reply could not be completed.
```

마지막 테스트는 `Checking`을 먼저 보낸 뒤 모델 오류를 발생시킵니다. 이미 열린 응답은 HTTP 200을 유지하고, UI 스트림의 오류가 `Chat`을 `error` 상태로 바꿉니다. 먼저 받은 `Checking`은 메시지에 남았습니다. 빈 답변을 만든 평문 불일치 테스트에서는 상태가 `ready`였으므로 두 증상을 상태와 본문으로 구분할 수 있습니다.

## 운영 함정과 실제 앱에서 확인할 순서

> **스트리밍 프록시 버퍼링과 OpenRouter 경유 운영 함정**: HTTP 스트림이 한 번 열리면 응답 헤더와 상태 코드(`200 OK`)는 이미 브라우저로 전송된 뒤입니다. 중간에 OpenRouter 같은 게이트웨이나 업스트림 모델에서 레이트 리밋·타임아웃이 발생해도 HTTP 상태 코드는 200으로 남기 때문에, API 게이트웨이 로그만 보면 정상 응답으로 오인하기 쉽습니다. 또한 Nginx나 리버스 프록시가 응답 버퍼링을 켜 두면 토큰이 한 번에 뭉쳐 도착합니다. OpenRouter를 경유할 때는 추가 네트워크 홉에 따른 TTFT 증가와 게이트웨이 장애 전파를 감안해 타임아웃·재시도 정책을 분리하고, OpenRouter API 키는 반드시 서버 라우트 환경 변수에만 보관하며 모델별 크레딧 한도와 키 로테이션 주기를 함께 관리해야 합니다.
{: .prompt-warning }

실제 앱에서 빈 응답이나 스트림 끊김을 추적할 때는 아래 순서로 확인합니다.

1. 첫 `data:` 이벤트와 헤더를 확인합니다. `text/event-stream`이라면 JSON의 `type`과 텍스트 조각 ID까지 봅니다. 범용 SSE 서버도 콘텐츠 유형은 같을 수 있습니다.
2. 답변이 비면 `DefaultChatTransport`에 평문이 들어가는지 확인합니다. `data:`가 그대로 보이면 평문 전송 쪽으로 SSE를 보내고 있는지 확인합니다.
3. 처음에는 텍스트가 보이다가 멈추면 HTTP 상태와 별개로 스트림의 `error` 이벤트와 `Chat`의 오류 상태를 확인합니다.
4. 형식이 맞고 결과도 완성되는데 배포 환경에서 한꺼번에 표시된다면, 서버와 브라우저에 각 조각이 도착하는 시점을 따로 기록합니다. 이번 테스트는 같은 프로세스에서 응답을 전달하므로 프록시 버퍼링이나 실제 모델 제공자의 전송 간격은 그 계측으로 확인해야 합니다.

### 배포 전 스트리밍 점검 체크리스트

- [ ] **서버 응답과 클라이언트 전송 짝 맞추기**: `createUIMessageStreamResponse`에는 `DefaultChatTransport`, `createTextStreamResponse`에는 `TextStreamChatTransport`가 정확히 연결되어 있는가?
- [ ] **오류 로깅과 공개 문구 분리**: Core `onError`에는 디버깅용 서버 로그를 남기고, UI 스트림 `onError`에는 내부 스택이나 공급자 키 정보가 빠진 안전한 문구만 내려보내는가?
- [ ] **HTTP 200 중도 오류 관측**: 스트림 중간 오류로 `Chat`이 `error` 상태로 전환될 때 부분 텍스트 잔류 처리와 재시도 UI가 준비되어 있는가?
- [ ] **프록시 버퍼링 및 게이트웨이 키 통제**: 리버스 프록시에서 SSE 버퍼링을 끄고, OpenRouter 등 게이트웨이 API 키를 서버 전용 환경 변수와 사용량 한도 아래에서 관리하는가?

{% linkpreview "https://ai-sdk.dev/docs/ai-sdk-ui/stream-protocol" %}
