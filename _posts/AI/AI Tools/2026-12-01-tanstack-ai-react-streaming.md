---
title: "TanStack AI로 React에 릴리스 노트 요약 스트리밍하기"
description: "Next.js에서 TanStack AI와 로컬 Ollama를 연결하고, 실제 요약이 React 화면에 나뉘어 표시되는 과정을 확인합니다."
date: 2026-12-01 04:00:00 +0900
tags: [ai, typescript, sse, frontend]
alt_url: /en/posts/tanstack-ai-react-streaming/
---

> Jekyll 릴리스 노트를 보내고, 모델이 답변을 다 쓰기 전에 React 화면에서 첫 문장을 읽을 수 있게 했습니다. 로컬 Ollama의 응답이 Next.js 라우트를 지나 화면에 표시되는 과정을 Chrome에서 확인했습니다.

> Next.js 16.4.6, React 19.3.1, Node.js 22.23.3에서 실행했습니다. TanStack 패키지는 `@tanstack/ai` 1.10.1, `@tanstack/ai-react` 1.3.0, `@tanstack/ai-ollama` 1.1.1을 사용했습니다. 요약은 Ollama 0.40.18에서 SmolLM2 135M으로 실제 생성했습니다.
{: .prompt-info }

## React에 연결할 서버 정하기

[Vercel AI SDK로 릴리스 노트를 스트리밍했을 때](/posts/vercel-ai-sdk-openrouter-streaming/)는 Next.js 서버가 OpenRouter의 응답을 브라우저에 전달했습니다. 이번에도 Next.js를 두고, 서버 응답을 TanStack AI의 SSE 형식으로 보냈습니다. React의 `useChat`은 `fetchServerSentEvents('/api/chat')`로 연결합니다. Next.js에서 시작하는 경우 `app/api/chat/route.ts`가 연결 지점입니다. [TanStack AI 빠른 시작](https://tanstack.com/ai/latest/docs/getting-started/quick-start)

React와 Ollama 사이에는 요청과 응답을 잇는 서버가 있습니다. React는 대화 메시지를 `POST /api/chat`으로 보냅니다. 서버의 Ollama 어댑터가 모델에 요청하고, `chat()`이 반환한 이벤트를 `toServerSentEventsResponse()`가 AG-UI 이벤트를 SSE로 인코딩해 HTTP 응답에 씁니다. 브라우저에서는 같은 요청의 응답으로 들어오는 조각이 `messages`에 합쳐집니다. [전송 문서](https://tanstack.com/ai/latest/docs/transports/overview)

| 상황 | 이 예제에서 쓰는 방식 |
| --- | --- |
| 같은 Next.js 화면에서 답변이 작성되는 중에도 보여주고 싶음 | `useChat`을 HTTP SSE 라우트에 연결합니다. |
| 사내 배치에서 완성된 요약 문자열만 필요함 | 서버에서 `chat({ …, stream: false })`로 결과를 받습니다. |
| 기존 스트리밍 백엔드에 React 화면을 붙이고 싶음 | 서버 이벤트 형식과 TanStack 클라이언트가 기대하는 형식을 먼저 대조합니다. |

[서버 전용 빠른 시작](https://tanstack.com/ai/latest/docs/getting-started/quick-start-server) · [전송 문서](https://tanstack.com/ai/latest/docs/transports/overview)

## Next.js에서 Ollama 응답을 SSE로 보내기

입력은 앞에서 사용한 Jekyll 4.4.0 공개 릴리스 노트 발췌문입니다. Ruby 2.7이 최소 지원 버전이라는 점, Liquid에서 강조할 코드 줄을 고르는 기능, 런타임 의존성 `csv`·`base64`·`json`이 들어 있습니다. 모델에게 원문에 있는 내용으로만 세 항목을 정리해 달라고 요청했습니다. [Jekyll 4.4.0 릴리스](https://github.com/jekyll/jekyll/releases/tag/v4.4.0)

실습에서는 Ollama 서버를 루프백 `4422` 포트에 띄웠습니다. `OLLAMA_HOST=127.0.0.1:4422 ollama serve`로 시작했다면 모델을 내려받는 `ollama pull smollm2:135m-instruct-q4_K_M`에도 같은 `OLLAMA_HOST`를 사용합니다. Next.js 서버와 Ollama를 한 컴퓨터에서 실행했으므로 서버 코드에서 루프백 주소로 연결할 수 있었습니다. [Ollama 어댑터](https://tanstack.com/ai/latest/docs/adapters/ollama) · [실습 모델 태그](https://ollama.com/library/smollm2:135m-instruct-q4_K_M)

아래는 `app/api/chat/route.ts`의 핵심입니다. `chat`, `chatParamsFromRequest`, `toServerSentEventsResponse`는 `@tanstack/ai`, `createOllamaChat`은 `@tanstack/ai-ollama`에서 가져옵니다. 잘못된 본문을 파싱할 때 유틸리티가 던지는 `Response`는 Route Handler에서 반환합니다. 실제로 깨진 JSON을 보내 HTTP 400을 확인했습니다. [빠른 시작의 본문 오류 처리](https://tanstack.com/ai/latest/docs/getting-started/quick-start#bad-request-bodies)

```ts
const model = 'smollm2:135m-instruct-q4_K_M'

export async function POST(request: Request) {
  try {
    const { messages, threadId, runId } = await chatParamsFromRequest(request)
    const stream = chat({
      stream: true,
      adapter: createOllamaChat(model, 'http://127.0.0.1:4422'),
      messages,
      threadId,
      runId,
      modelOptions: { model, options: { temperature: 0, num_predict: 192 } },
    })
    return toServerSentEventsResponse(stream)
  } catch (error) {
    if (error instanceof Response) return error
    throw error
  }
}
```

## 답변 영역에서 텍스트 파트 읽기

클라이언트 컴포넌트에서는 `@tanstack/ai-react`의 훅과 연결 어댑터를 사용합니다. 버튼에서 `sendMessage(prompt)`를 부르고, 응답 메시지의 `parts` 가운데 `type === 'text'`인 내용만 화면에 씁니다. 예제는 한 번의 요약을 보여 주므로 모든 응답 텍스트를 한 영역에 합쳤습니다. 여러 턴을 보여주는 채팅이라면 메시지별 영역을 유지해야 이전 답변에 새 답변이 붙지 않습니다. [React 빠른 시작](https://tanstack.com/ai/latest/docs/getting-started/quick-start#3-render-the-chat)

```tsx
const liveConnection = fetchServerSentEvents('/api/chat')

// Inside the React client component
const { messages, sendMessage, isLoading, error } = useChat({
  connection: liveConnection,
  threadId: 'release-summary',
})
const text = messages.filter(({ role }) => role === 'assistant')
  .flatMap(({ parts }) => parts)
  .map((part) => part.type === 'text' ? part.content : '')
  .join('')
```

실습은 고정 `threadId`를 사용했습니다. 여러 사용자의 대화를 저장하는 앱에서는 실제 대화 ID를 사용하고 서버에서 조회와 실행 권한을 확인합니다. 화면에서는 `isLoading`으로 수신 중 상태를 표시했습니다. `error`도 따로 읽어 두어야 응답 중간에 실패했을 때 이미 받은 텍스트를 완료된 요약으로 표시하는 일을 피할 수 있습니다. [채팅 영속성](https://tanstack.com/ai/latest/docs/persistence/chat-persistence)

## Chrome에서 실제 요청과 화면 대조하기

Chrome에서 버튼을 한 번 눌렀습니다. `POST /api/chat`의 응답은 HTTP 200과 `text/event-stream`이었고, 이 실행에서 `TEXT_MESSAGE_CONTENT` 이벤트가 45개 왔습니다. 각 이벤트의 `delta`를 순서대로 합친 값은 화면의 최종 텍스트와 같았습니다. 완료 전에 부분 텍스트가 여러 차례 표시됐고 마지막에 `RUN_FINISHED`를 확인했습니다.

![왼쪽에 Jekyll 원문이 보이고 오른쪽에 SmolLM2 요약의 마지막 문장이 작성 중인 React 화면](/assets/images/2026-12-01/tanstack-ai-react-streaming-partial.webp)
_그림 1. 수신 중 캡처에서 마지막 줄은 csv까지 도착했습니다._

![같은 요청의 완료 화면에서 Liquid 변경과 csv, base64, json 의존성은 보이지만 Ruby 조건이 누락된 모습](/assets/images/2026-12-01/tanstack-ai-react-streaming.webp)
_그림 2. 같은 요청이 끝난 화면입니다. Ruby 2.7 조건은 왼쪽 원문에만 있습니다._

실제 모델이 Liquid 변경과 의존성 이름을 그대로 돌려줬지만, 요청한 세 가지 중 Ruby 2.7 최소 버전을 빠뜨렸습니다. 스트림이 정상적으로 끝났다는 기록과 원문의 필수 내용이 남았다는 확인을 따로 봐야 합니다. 이 글의 실행 화면은 모두 로컬 모델이 생성한 결과입니다. [브라우저에 초안을 저장하는 승인 실습](/posts/tanstack-ai-draft-approval/)에서는 동일한 릴리스 입력으로 모델 응답을 고정해 버튼과 저장 동작을 점검했습니다.

## 정리

- 최초 연결에서는 네트워크 탭에서 `text/event-stream`이 돌아오는지와 응답이 끝나기 전에 글자가 나타나는지를 함께 봅니다.
- React에서 `messages`의 텍스트 파트와 진행 상태를 따로 읽습니다. 운영 환경에 프록시가 있으면 배포 주소에서도 응답 조각이 제때 도착하는지 확인합니다.
- 릴리스 노트처럼 버전과 의존성 이름이 중요한 요약은 스트리밍 완료 상태와 별개로 원문에 대조합니다.
