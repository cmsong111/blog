---
title: "Vercel AI SDK로 릴리스 노트 요약 스트리밍하기"
description: "Next.js 서버에서 Vercel AI SDK의 UI 메시지 스트림을 만들고 React에서 도착한 텍스트를 표시합니다. OpenRouter 실제 요청 로그와 로컬 오류·중지 테스트를 함께 확인합니다."
date: 2026-12-01 00:00:00 +0900
tags: [ai, llm, typescript, sse]
alt_url: /en/posts/vercel-ai-sdk-openrouter-streaming/
---

> Jekyll 4.4.0 릴리스 노트를 입력하면 요약이 도착하는 순서대로 브라우저에 표시됩니다. Next.js의 서버 라우트에서 OpenRouter를 호출하고, Vercel AI SDK 7의 스트리밍 응답을 `useChat`으로 받았습니다.

> 실행 환경은 Node.js 22.23.3, Next.js 16.4.6, `ai` 7.0.185, `@ai-sdk/react` 4.0.190, `@openrouter/ai-sdk-provider` 3.1.0입니다. 본문의 코드는 OpenRouter 응답을 모의한 로컬 브라우저에서도 다시 실행했고, 아래 실제 요청 화면은 12월 1일의 무료 호출에서 캡처했습니다.
{: .prompt-info }

## 릴리스 노트 요약을 브라우저로 옮기기

[OpenRouter 응답에서 모델과 사용량을 확인한 실습](/posts/openrouter-compare-models/)의 Jekyll 4.4.0 발췌문을 입력란에 미리 채웠습니다. 요약을 기다리는 동안 일부 문장부터 읽을 수 있게 했습니다. 브라우저는 `/api/chat`에 텍스트를 보내고, Next.js 서버가 OpenRouter에 요청합니다. 서버는 모델 출력을 UI 메시지 이벤트로 돌려주고, 브라우저가 도착한 이벤트를 반영합니다.

| 화면에서 필요한 동작 | 쓰는 방식 |
| --- | --- |
| 응답을 다 받은 뒤 결과 한 건 표시 | 일반 HTTP 응답 |
| 생성 중 텍스트와 요청 상태 표시 | AI SDK의 UI 메시지 스트림과 `useChat` |

요약은 화면에서 읽는 텍스트로 받습니다. 결과를 다음 프로그램으로 넘길 때는 [JSON 스키마로 응답을 검증한 예제](/posts/openrouter-json-schema-structured-output/)처럼 필드와 타입을 확인하는 단계가 필요합니다.

## 무료 모델로 실행한 조건

OpenRouter 워크스페이스의 **키** 메뉴에서 1시간 후 만료되는 실습 키를 발급했습니다. 키는 Next.js 서버에서만 읽도록 했습니다. 브라우저가 전송하는 데이터는 입력란의 릴리스 노트이며, 모델 호출은 서버에서 처리합니다. [OpenRouter 키 발급](https://learn.openrouter.ai/courses/first-request/create-an-api-key)

요청에는 `openrouter/free`를 지정했습니다. 이 ID는 요청에 맞는 가용 무료 모델을 고르는 라우터라 실행마다 선택되는 모델이 달라질 수 있습니다. 요청 한도도 적용됩니다. 화면에는 요청한 ID를 표시하고, 실제로 응답한 모델은 OpenRouter 로그에서 확인했습니다. [무료 모델 라우터](https://openrouter.ai/docs/guides/routing/routers/free-router)

## 서버에서 UI 메시지 스트림 반환하기

서버는 사용자 메시지 한 건에서 12,000자 이내의 비어 있지 않은 텍스트를 받습니다. 입력란에도 같은 제한을 둡니다. 아래는 `app/api/chat/route.ts`의 `POST` 안에서 검사된 UI 메시지 `message`를 모델에 넘기는 부분입니다. `openrouter`는 서버 환경 변수의 키로 `createOpenRouter`를 호출해 만듭니다. 이 코드는 나머지 네 함수를 `ai`에서 가져옵니다.

```ts
const result = streamText({
  model: openrouter.chat('openrouter/free'),
  instructions: 'Summarize the release notes in three bullets using only the input.',
  messages: await convertToModelMessages([message]),
  abortSignal: request.signal,
  maxOutputTokens: 600,
});

return createUIMessageStreamResponse({
  stream: toUIMessageStream({ stream: result.stream }),
});
```

서버에서 받은 모델 스트림을 `toUIMessageStream`으로 UI 메시지 이벤트로 바꿨습니다. `createUIMessageStreamResponse`는 그 이벤트를 서버 전송 이벤트(SSE) 응답으로 보냅니다. Next.js 라우트와 React 화면 사이에서 주고받는 이벤트 형식은 AI SDK가 맡습니다. v7에서는 이 두 함수를 독립적으로 사용할 수 있습니다. [스트림 프로토콜](https://ai-sdk.dev/docs/ai-sdk-ui/stream-protocol) · [AI SDK 7 마이그레이션](https://ai-sdk.dev/docs/migration-guides/migration-guide-7-0)

## 브라우저에서 받은 텍스트와 상태 표시하기

새 요약을 시작할 때는 기존 결과를 비우고 현재 입력만 보냈습니다. 응답을 받는 동안 React의 `useChat`이 메시지 상태를 갱신합니다. 화면은 마지막 어시스턴트 응답의 텍스트 조각을 이어 붙여 표시합니다. 이 방식에서는 아직 생성이 끝나지 않은 문장도 먼저 볼 수 있습니다. [AI SDK 채팅 UI](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot)

아래는 클라이언트 컴포넌트에서 마지막 어시스턴트 메시지의 텍스트 조각을 화면에 표시할 문자열로 만드는 부분입니다. `useChat`은 `@ai-sdk/react`, `DefaultChatTransport`는 `ai`에서 가져옵니다.

```tsx
const { messages, status, sendMessage, setMessages, stop, error } = useChat({
  transport: new DefaultChatTransport({ api: '/api/chat' }),
});
const reply = messages.findLast(message => message.role === 'assistant');
const summary = reply?.parts
  .filter(part => part.type === 'text')
  .map(part => part.text)
  .join('') ?? '';
```

폼에서 새 요약을 보낼 때는 `setMessages([])`로 이전 결과를 비우고 `sendMessage({ text })`를 호출합니다. 수신 중지는 별도 버튼에 `type="button"`을 지정하고 `stop()`에 연결합니다. 초기에는 중지 버튼이 시작 버튼으로 전환되면서 폼이 다시 제출되는 경우가 있었습니다.

## 실제 브라우저 응답과 요청 로그 확인하기

2026년 12월 1일 00:12(한국 시간)에 로컬 브라우저에서 요약을 요청했습니다. 응답이 들어오는 중에는 버전과 첫 번째 문장의 일부가 먼저 보였습니다.

![응답 수신 중 상태에서 Jekyll 버전과 첫 번째 요약 항목의 일부가 표시된 화면](/assets/images/2026-12-01/vercel-ai-sdk-streaming.webp)
_그림 1. 실제 `openrouter/free` 요청을 수신하는 중, 첫 번째 요약 항목의 일부가 표시된 화면입니다._

스트림이 끝나자 **요약 완료**가 표시됐습니다. 최소 지원 Ruby 2.7, Liquid 코드 블록 강조 줄 선택, 런타임 gem 의존성 세 가지가 각각 요약에 남았습니다.

![요약 완료 상태에서 Jekyll 4.4.0의 변경 사항 세 가지가 표시된 화면](/assets/images/2026-12-01/vercel-ai-sdk-summary-complete.webp)
_그림 2. 같은 실제 요청이 끝나고 Jekyll 4.4.0의 변경 사항 세 가지가 표시됐습니다._

OpenRouter 요청 로그에서 이 실행은 **Particle-1 (free)** 모델과 **Particle AI** 제공업체로 기록됐습니다. 입력 196토큰, 출력 190토큰, 비용 US$0.00은 이 요청 한 건의 값입니다.

![OpenRouter 로그에서 Particle-1 무료 모델과 Particle AI 제공업체 및 US$0.00 비용이 표시된 행](/assets/images/2026-12-01/openrouter-free-request-log.webp)
_그림 3. 앱에서 보낸 모델 ID는 openrouter/free였고, 로그에서 실제 추론 모델과 비용을 확인했습니다._

## 로컬에서 중지와 오류 처리 확인하기

이 검증에는 Next.js 서버와 React 브라우저 화면을 사용하고 OpenRouter 응답만 고정했습니다. 빈 입력·길이 초과·잘못된 역할은 라우트에서 400으로 거절됐고, 서버 키가 없으면 503을 반환했습니다. 공급업체 429를 모의했을 때 브라우저는 HTTP 200으로 열린 SSE에서 `error` 이벤트를 받았습니다. 화면에 오류가 표시됐고 다음 요청은 완료됐습니다. 스트림을 중지한 뒤에는 받은 텍스트가 남았고 폼이 다시 전송되지 않았습니다. [OpenRouter 오류 처리](https://openrouter.ai/docs/api_reference/errors-and-debugging)

- 브라우저의 Network 탭에서 `/api/chat` 응답의 `Content-Type: text/event-stream`과 `x-vercel-ai-ui-message-stream: v1`을 확인합니다. `text-delta`가 `finish` 전에 도착하는데도 화면이 한 번에 갱신되면 React에서 텍스트 조각을 읽는 경로부터 확인합니다.
- 요청한 모델 ID는 앱에서 확인했습니다. 실제로 응답한 모델과 제공업체, 비용은 OpenRouter 요청 로그에서 확인했습니다. [OpenRouter 요청 로그 안내](https://openrouter.ai/blog/announcements/activity-dashboard/#click-a-chart-land-in-the-logs)
