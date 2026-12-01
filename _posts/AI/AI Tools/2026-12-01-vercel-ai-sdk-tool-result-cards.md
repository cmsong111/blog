---
title: "Vercel AI SDK 채팅에서 도구 호출 상태를 카드로 표시하기"
description: "Jekyll 버전 조회 도구의 호출과 결과를 Vercel AI SDK의 메시지 조각으로 읽고, 채팅에서 대기와 성공, 실패 상태를 카드로 보여줍니다."
date: 2026-12-01 00:30:00 +0900
tags: [ai, typescript, tool-calling, frontend]
alt_url: /en/posts/vercel-ai-sdk-tool-result-cards/
---

> Jekyll 버전 조회를 채팅에 붙여 입력을 받는 중, 조회 중, 결과 도착, 오류를 각각 카드에 표시했습니다. 조회 결과가 없는 경우와 도구의 실행 자체가 실패한 경우도 같은 입력 흐름에서 비교했습니다.

> Node.js 22.23.3, `ai` 7.0.185, Zod 4.6.7, React와 React DOM 19.3.1에서 확인했습니다. 모델 이벤트는 `MockLanguageModelV4`로 재현했고, 검증과 스트림 변환, 카드 렌더링에는 실제 패키지를 사용했습니다.
{: .prompt-info }

## 요약 텍스트에 조회 결과 붙이기

[릴리스 노트를 실시간으로 요약한 화면](/posts/vercel-ai-sdk-openrouter-streaming/)은 메시지의 텍스트 조각을 도착하는 순서대로 표시했습니다. 버전 조회를 붙이니 요약 외에도 보여줄 정보가 생겼습니다. 어느 버전을 요청했는지, 아직 조회 중인지, 원문 링크를 찾았는지는 답변 문장이 완성되기 전에 알 수 있습니다. 그래서 대화문은 그대로 표시하고 조회 결과를 카드로 렌더링했습니다.

조회 대상은 공개된 Jekyll 4.4.0 릴리스 노트 세 문장으로 고정했습니다. 카드에 최소 지원 Ruby 2.7, Liquid의 코드 강조 줄 지정, `csv`·`base64`·`json` 런타임 의존성과 원문 링크를 담았습니다. 모델이 알려주는 요약과 카드에 넣을 근거를 함께 보되, 카드의 버전과 링크는 서버 조회 결과에서 읽습니다. [Jekyll 4.4.0 릴리스 노트](https://github.com/jekyll/jekyll/releases/tag/v4.4.0)

## 모델의 도구 호출을 서버가 실행하는 흐름

`lookupRelease`는 서버에 등록한 읽기 전용 도구입니다. 모델은 함수 이름과 버전 인자를 생성합니다. AI SDK가 Zod 입력 스키마로 인자를 검증한 뒤 `execute`를 호출합니다. 로컬 조회 대상은 버전 하나뿐이어서, 정상적인 형식의 다른 버전은 `found: false`를 반환합니다. 프로그램에서 모델·서버의 역할을 나누는 방식은 [함수 호출의 동작 원리](/posts/llm-tool-use-and-function-calling-mechanisms/)와 같습니다. [AI SDK 도구 호출](https://ai-sdk.dev/docs/ai-sdk-core/tools-and-tool-calling)

검증에서는 `streamText`가 만든 이벤트를 `toUIMessageStream`에 넘기고, `createUIMessageStreamResponse`로 서버 전송 이벤트(SSE) 응답을 만들었습니다. 전송 계층이 이 응답에서 UI 이벤트를 읽으면 메시지의 `parts`에 텍스트와 `tool-lookupRelease`가 함께 들어옵니다. 도구 이름은 등록한 키에서 왔고, 같은 호출에 속한 입력과 출력은 `toolCallId`로 이어집니다. 이 ID를 React의 카드 키로 사용하면 진행 상태와 결과를 한 자리에서 갱신할 수 있습니다. [AI SDK 채팅 도구 사용](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-tool-usage) · [UI 스트림 프로토콜](https://ai-sdk.dev/docs/ai-sdk-ui/stream-protocol)

## 카드에 표시한 네 가지 상태

| 도구 조각의 상태 | 카드에 표시한 내용 |
| --- | --- |
| `input-streaming` | 버전 인자가 들어오는 중이므로 **조회 준비 중**을 표시합니다. |
| `input-available` | 유효한 버전이 정해졌으므로 **Jekyll 4.4.0 조회 중**을 표시합니다. |
| `output-available` | 버전을 찾았다면 릴리스 노트와 링크를, 조회 대상에 없다면 결과 없음 안내를 표시합니다. |
| `output-error` | 입력 검증이나 실행이 실패했으므로 사용자용 오류 문구를 표시합니다. |

`input-streaming`에서도 일부 필드가 먼저 보일 수 있습니다. 그 값은 조립 중인 입력이므로 카드에 버전을 확정해서 표시하는 시점을 `input-available`로 잡았습니다. 부분 입력 이벤트를 제공하는 모델에서는 준비 상태를 볼 수 있고, 입력이 한 번에 오면 완성된 인자부터 표시할 수 있습니다. `output-available`은 도구가 결과를 돌려줬다는 뜻입니다. 그 결과를 어떻게 보여줄지는 `found` 값으로 판단했습니다. [AI SDK 채팅 도구 사용](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-tool-usage)

메시지의 `parts`에서 `type`이 `tool-lookupRelease`인 조각을 이 컴포넌트에 넘깁니다. 호출별로 카드를 유지하려면 컴포넌트를 렌더링하는 곳에서 `toolCallId`를 `key`로 사용합니다. `lookup-tools`에서는 서버의 도구 정의로부터 `InferUITools<typeof tools>`를 사용해 `LookupTools` 타입을 내보냅니다. 아래 코드는 브라우저에 보낼 조회 결과의 버전과 링크만 사용하는 카드입니다.

```tsx
import type { ToolUIPart } from 'ai';
import type { LookupTools } from './lookup-tools';

export function ReleaseLookupCard({ part }: { part: ToolUIPart<LookupTools> }) {
  switch (part.state) {
    case 'input-streaming':
      return <p>Preparing lookup…</p>;
    case 'input-available':
      return <p>Looking up Jekyll {part.input.version}…</p>;
    case 'output-available':
      return part.output.found
        ? <a href={part.output.url}>Jekyll {part.output.version} release notes</a>
        : <p>No release found.</p>;
    case 'output-error':
      return <p>Release lookup failed.</p>;
    default:
      return null;
  }
}
```

읽기 전용 실습이라 승인 상태는 기본 분기로 처리합니다. 승인하는 흐름을 추가하면 승인 요청과 결정 상태에도 별도의 화면을 둡니다. [채팅 도구 상태](https://ai-sdk.dev/docs/ai-sdk-ui/chatbot-tool-usage)

![로컬 모의 모델의 Jekyll 조회에서 입력 수신, 인자 확정, 출력 도착, 오류로 렌더링된 채팅 카드](/assets/images/2026-12-01/vercel-ai-sdk-tool-result-card-states.webp)
_그림 1. 모의 모델 이벤트로 렌더링한 카드 여섯 개입니다. 위쪽은 성공한 조회의 세 시점이고, 아래쪽은 결과 없음, 실행 오류, 잘못된 입력입니다._

## 로컬 조회에서 확인한 결과

테스트에서 `DefaultChatTransport`가 SSE 응답을 읽도록 연결하고, `readUIMessageStream`으로 메시지 상태를 확인했습니다. React는 각 상태에서 실제 카드의 정적 HTML을 생성했습니다. 네 경우 모두 카드의 호출 ID는 해당 호출의 결과가 올 때까지 유지됐습니다. 처음의 안내 문장과 조회 뒤의 짧은 답변도 별개의 텍스트 조각 두 개로 남았습니다.

| 넣은 입력과 조건 | 관찰한 이벤트와 결과 |
| --- | --- |
| `4.4.0` 조회 | `tool-output-available`을 받고 Jekyll 4.4.0과 원문 링크를 표시했습니다. |
| `9.9.9` 조회 | `tool-output-available`을 받고 로컬 데이터에 해당 버전이 없다고 표시했습니다. |
| 조회 함수에서 의도적으로 예외 발생 | `tool-output-error`가 도착했고, 카드에는 내부 오류 메시지 대신 짧은 실패 안내가 표시됐습니다. |
| `latest` 입력 | `tool-input-error`가 `output-error` 상태로 반영됐습니다. 입력 검증 단계에서 차단돼 조회 함수는 실행되지 않았습니다. |

테스트는 모델 호출 단계를 최대 두 번으로 제한했습니다. 첫 단계에서 도구 호출을 받고, 두 번째 단계에 같은 `toolCallId`의 도구 결과가 전달됐는지 확인했습니다. 카드는 도구 결과가 도착했을 때 이미 렌더링할 수 있었습니다. 뒤에 이어진 문장은 그 카드와 별도로 갱신됐습니다. [AI SDK 로컬 테스트](https://ai-sdk.dev/docs/ai-sdk-core/testing)

## 조회 카드로 표시할 범위 정하기

| 화면에서 필요한 정보 | 적합한 표시 방식 |
| --- | --- |
| 답변 문장만 읽으면 되는 요약 | 텍스트 조각을 이어 붙입니다. |
| 조회 진행 상태, 버전, 출처 | 도구 조각에서 각 필드를 읽어 카드에 표시합니다. |
| 사용자의 권한이 필요한 작업 | 서버의 권한 확인과 승인 흐름을 먼저 설계합니다. |

카드에 표시할 필드는 전송 전에 정하는 편이 좋았습니다. 제가 쓴 결과에는 버전, 공개 릴리스 노트, 원문 링크만 들어갑니다. 실행 예외가 났을 때는 `toUIMessageStream`의 오류 처리를 통해 브라우저에 보낼 문구를 정했습니다. 서비스에 적용할 때는 응답 텍스트와 서버 로그까지 포함해 어떤 정보가 전달되는지 확인합니다. 사용자별 조회 권한이 있다면 서버에서 요청마다 확인해야 합니다.

- 같은 도구 호출의 상태는 `toolCallId`로 연결합니다.
- 조회 결과 없음과 실제 실행 오류에 각각 다른 안내를 표시합니다.
- 잘못된 입력이 조회 함수에 도달하기 전에 검증되는지 확인합니다.
