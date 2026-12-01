---
title: "Vercel AI SDK 채팅에서 새로고침 뒤 기록 복구하기"
description: "Jekyll 릴리스 노트 요약 대화를 대화 ID로 저장하고 새로고침 뒤 복구합니다. 저장 시점과 중지된 응답의 처리도 확인합니다."
date: 2026-12-01 00:50:00 +0900
tags: [ai, typescript, storage, sse]
alt_url: /en/posts/vercel-ai-sdk-chat-history-persistence/
---

> Jekyll 4.4.0 릴리스 노트 요약을 대화 ID로 저장하고, 브라우저에서 같은 주소를 새로고침해 원문과 답변을 복구했습니다. 후속 답변을 중지한 뒤 다시 새로고침해 복구되는 메시지도 확인했습니다.

> 검증 환경은 Node.js 22.23.3, Next.js 16.4.6, `ai` 7.0.185, `@ai-sdk/react` 4.0.190입니다. 로컬 Chrome에서 `MockLanguageModelV4` 응답을 받고, 메시지는 임시 JSON 파일에 저장했습니다. [AI SDK 테스트 가이드](https://ai-sdk.dev/docs/ai-sdk-core/testing)
{: .prompt-info }

## 한 번의 요약을 대화로 이어가기

[릴리스 노트 요약 스트리밍 예제](/posts/vercel-ai-sdk-openrouter-streaming/)는 새 원문을 보낼 때 이전 메시지를 비우고, 가장 최근 메시지 하나만 서버에 보냈습니다. 같은 요약에 이어 “한 줄로 다시 요약해 주세요”라고 요청하려면 첫 입력과 답변을 다시 모델에 전달할 수 있어야 합니다.

대화마다 고정된 대화 ID를 두고 메시지를 이 ID 아래에 저장했습니다. 새 채팅 인스턴스를 만들 때 같은 ID로 읽은 저장본을 초기 메시지에 넣었습니다. 각 메시지에도 ID가 있습니다. 사용자 메시지는 기존 ID를 보존하고, 응답 메시지는 서버의 `generateMessageId`에서 만든 ID를 사용했습니다. 브라우저로 보낸 응답과 저장한 메시지의 ID가 같으면 복구한 화면에서도 같은 항목을 안정적으로 가리킬 수 있습니다. [대화 및 메시지 ID](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-message-persistence)

## 저장 형식과 다음 요청의 입력 정하기

저장 단위는 `UIMessage[]`입니다. 요약 텍스트와 함께 역할, 메시지 ID, 메시지 조각을 보존합니다. 테스트에서도 어시스턴트 메시지의 첫 번째 조각은 텍스트가 아닌 `step-start`였습니다. 복구한 화면에 텍스트를 표시할 때는 앞선 예제처럼 `type`이 `text`인 조각을 골라 이어 붙입니다.

브라우저는 대화 ID와 마지막 사용자 메시지를 보냅니다. 서버는 해당 ID의 저장본을 읽고 새 사용자 메시지를 붙입니다. 이 메시지 묶음을 `safeValidateUIMessages`로 검사하고, 모델을 부르는 시점에 `convertToModelMessages`를 적용했습니다. 응답을 변환하는 `toUIMessageStream`에도 같은 묶음을 `originalMessages`로 넘겼습니다. 이렇게 하면 완료 콜백에서 기존 메시지부터 이번 응답까지 이어진 목록을 받을 수 있습니다. [서버에서 메시지 검증과 저장](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-message-persistence)

상세 페이지를 열 때는 서버 컴포넌트에서 URL의 대화 ID로 저장본을 읽습니다. 클라이언트의 `useChat`에 같은 ID와 `messages: initialMessages`를 넘겨 초기 채팅을 구성합니다.

```jsx
// app/history/[id]/page.jsx — 대화 ID 확인 이후 발췌
const messages = await loadChat(id);
return <HistoryChat key={id} id={id} initialMessages={messages} />;
```

```jsx
// app/history/[id]/history-chat.jsx — HistoryChat 내부 발췌
const { messages, sendMessage, status, stop } = useChat({
  id,
  messages: initialMessages,
  transport,
});
```

## 답변이 끝난 시점에 한 턴 저장하기

이 예제에서는 사용자 입력과 그에 대한 답변을 한 턴으로 저장했습니다. 스트리밍 도중에는 클라이언트 화면이 부분 텍스트를 표시합니다. 서버 쪽에서는 `toUIMessageStream`의 `onEnd`에서 결과 상태가 `completed`이고 종료 사유가 `stop`일 때만 전체 메시지 목록을 저장합니다. `onEnd`는 중단 경로에서도 호출될 수 있어, 저장 전에 상태를 확인하는 단계가 필요합니다. [스트림 완료 시 메시지 저장](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-message-persistence)

```js
// app/api/chat/route.js — 모델 호출 이후 발췌
return createUIMessageStreamResponse({
  stream: toUIMessageStream({
    stream: result.stream,
    originalMessages,
    generateMessageId: randomUUID,
    async onEnd({ messages, outcome, finishReason }) {
      if (outcome.status === 'completed' && finishReason === 'stop') {
        await saveChat(id, messages);
      }
    },
  }),
});
```

| 발생한 일 | 저장소에서 읽은 결과 |
| --- | --- |
| 첫 요약이 정상 완료됨 | Jekyll 원문과 완성된 답변 한 쌍 |
| 다음 요청에서 부분 텍스트를 받은 뒤 중지 | 마지막으로 완료한 턴까지의 기록 |
| 같은 대화 ID로 새 채팅 인스턴스를 시작 | 저장한 두 메시지를 초기값으로 복구 |

여기서는 완료와 미완료를 나누는 기준을 단순하게 두었습니다. 사용자가 작성한 질문도 별도로 보존해야 하는 서비스라면, 사용자 메시지의 저장 시점과 응답의 완료 상태를 따로 설계할 수 있습니다. 재시도 화면에서도 두 상태를 구분할 수 있습니다.

## 같은 대화 URL을 새로고침하기

로컬 Chrome에서 요약을 완료한 뒤 같은 대화 주소를 새로고침했습니다. 페이지 상단에 **불러온 메시지 2개**가 표시됐고, 아래에는 Jekyll 원문과 요약이 나타났습니다. 두 메시지 ID는 저장본과 일치했습니다. 새로고침할 때는 서버가 파일에서 메시지를 읽었고, 모의 모델 호출은 첫 요약 요청에서만 기록됐습니다.

같은 대화에서 한 줄 요약을 요청했을 때 모델에는 사용자, 어시스턴트, 사용자 순서로 메시지가 전달됐습니다. 후속 답변의 일부가 화면에 나타난 뒤 **응답 중지**를 눌렀습니다. 이 브라우저 실행에서 서버 콜백은 `isCancelled: true`와 `outcome.status: 'unknown'`을 받았습니다. 완료 조건에 해당하지 않아 저장을 건너뛰었고, 다시 새로고침하자 첫 질문과 답변 두 건이 복구됐습니다.

![같은 대화 ID 아래 Jekyll 4.4.0 질문과 답변 두 건이 복구된 브라우저 화면](/assets/images/2026-12-01/vercel-ai-sdk-chat-history-restored.webp)
_그림 1. 로컬 Chrome에서 모의 후속 응답을 중지하고 새로고침하자 ‘불러온 메시지 2개’와 처음 완료한 질문·답변이 표시됐습니다._

## 진행 중 스트림을 다시 붙이는 경우

이 실습은 새 채팅 인스턴스에 마지막 저장본을 채웁니다. 생성 중 연결이 끊겨도 같은 SSE 응답을 이어 받고 싶다면 대화 ID와 별개로 활성 스트림 ID를 보관하고, 클라이언트가 다시 연결할 경로와 스트림 저장소를 구성해야 합니다. 재연결을 지원하는 구성에서는 클라이언트의 `stop()`이 연결 종료를 뜻할 수 있으므로, 작업 자체를 취소할 경로도 설계합니다. [스트림 재개 가이드](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-resume-streams)

- 여러 사용자가 접근하는 서비스에서는 서버에서 인증된 사용자와 대화 ID를 함께 확인한 뒤 저장본을 읽거나 씁니다.
- 같은 대화에 요청이 겹칠 수 있다면 완료 순서가 엇갈려 최근 기록을 덮어쓰는 상황을 점검합니다. 저장소의 버전 검사나 트랜잭션으로 충돌을 처리할 수 있습니다.
- 복구 테스트에는 정상 응답, 미완성 응답, 동일 ID 재접속을 넣고 화면과 저장 기록을 각각 확인합니다.

