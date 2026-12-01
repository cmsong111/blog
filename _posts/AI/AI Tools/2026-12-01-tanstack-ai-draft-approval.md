---
title: "TanStack AI로 릴리스 초안을 저장하기 전에 승인받기"
description: "React에서 TanStack AI 도구 호출을 승인하기 전에 초안을 보여주고, 승인·거절에 따른 브라우저 저장값을 확인합니다."
date: 2026-12-01 04:10:00 +0900
tags: [ai, typescript, tool-calling, frontend]
alt_url: /en/posts/tanstack-ai-draft-approval/
---

> 요약을 다시 읽어보고 필요할 때만 저장하고 싶었습니다. TanStack AI가 초안 저장 요청을 넘기면 React에서 저장될 문장을 먼저 보여 주고, 승인한 뒤에만 브라우저에 반영하도록 만들었습니다.

> Next.js 16.4.6, React 19.3.1, Zod 4.6.7, `@tanstack/ai` 1.10.1, `@tanstack/ai-react` 1.3.0, `@tanstack/ai-ollama` 1.1.1로 실행했습니다. 도구 호출과 후속 문장은 모의 Ollama 응답입니다. 버튼, HTTP 재개 요청, 브라우저 저장은 Chrome에서 실제로 확인했습니다.
{: .prompt-info }

## 저장하기 전에 보여 줄 내용 정하기

[React에 실시간 요약을 붙인 예제](/posts/tanstack-ai-react-streaming/)에서는 Jekyll 4.4.0 릴리스 노트를 실제 모델에 보냈습니다. 이번에는 같은 원문을 왼쪽에 두고, 오른쪽에서 `save_release_draft`가 받은 Markdown을 검토합니다. 제가 확인할 동작은 그 문장이 저장되는 시점입니다. 승인과 거절에서 제안이 달라지지 않도록 모의 서버가 같은 본문을 보내게 했습니다. [클라이언트 도구](https://tanstack.com/ai/latest/docs/tools/client-tools)

실습에서 저장 위치는 이 사이트의 `localStorage` 한 슬롯입니다. 승인 카드의 문장과 저장소에서 읽은 문자열을 따로 표시했습니다. 그래야 모델이 후속 답변으로 저장했다고 말하더라도 실제로 어떤 값이 남았는지 대조할 수 있습니다. 스키마는 입력의 형태와 길이를 검사합니다. 요약에 사실 오류가 있는지는 원문과 미리보기를 읽어서 판단합니다.

| 저장 요구사항 | 실행 위치 또는 확인할 설정 |
| --- | --- |
| 지금 보고 있는 브라우저에 초안 하나를 두고 싶음 | `.client()`에서 승인 후 `localStorage`에 씁니다. |
| 팀에서 같은 초안을 열거나 여러 기기에서 편집함 | 서버 도구에서 사용자와 대상의 권한을 확인하고 공용 저장소에 씁니다. |
| 새로고침 뒤에도 같은 승인 요청을 복구해야 함 | 스레드와 실행 상태, 대기 중인 인터럽트를 보관하고 새로고침 뒤 클라이언트에서 복원합니다. |

[도구 실행 위치](https://tanstack.com/ai/latest/docs/tools/client-tools) · [채팅 영속성](https://tanstack.com/ai/latest/docs/persistence/chat-persistence#interrupts-survive-a-restart)

## 도구 정의는 공유하고 저장은 React에서 실행하기

공통 파일에서 Zod로 입출력을 선언하고 `needsApproval: true`를 설정했습니다. 서버에는 이 정의를 전달하고, React에는 저장 함수가 붙은 구현을 전달합니다. `toolDefinition`은 `@tanstack/ai`, `z`는 `zod`에서 가져옵니다. `draft-saved` 이벤트는 저장 성공 뒤에 화면이 슬롯을 다시 읽도록 하는 이 앱의 이벤트입니다. [클라이언트 도구 설정과 실행](https://tanstack.com/ai/latest/docs/tools/client-tools)

```ts
// lib/draft.ts
export const storageKey = 'ai-tools.release-draft'

export const saveReleaseDraft = toolDefinition({
  name: 'save_release_draft',
  description: 'Save a release-draft Markdown string to this browser.',
  inputSchema: z.object({ markdown: z.string().min(1).max(4000) }),
  outputSchema: z.object({ saved: z.boolean() }),
  needsApproval: true,
})

// In the React client module
const saveReleaseDraftClient = saveReleaseDraft.client(({ markdown }) => {
  try {
    localStorage.setItem(storageKey, markdown)
    window.dispatchEvent(new Event('draft-saved'))
    return { saved: true }
  } catch {
    return { saved: false }
  }
})
```

## 승인 이후의 요청도 같은 라우트에서 받기

`app/api/approval/route.ts`에서 `chatParamsFromRequest(request)`로 메시지, 실행 ID와 `resume`을 읽습니다. 다음 코드는 `POST` 안에서 그 값을 넘기는 부분입니다. `4423`은 모의 서버의 포트입니다. 이 서버는 Ollama 형식의 `POST /api/chat`에 대해 처음에는 `save_release_draft` 호출을 NDJSON으로 보내고, 도구 결과가 포함된 요청에는 그 결과에 맞춘 짧은 문장을 보냈습니다. [Ollama Chat API](https://docs.ollama.com/api/chat) · [도구 승인](https://tanstack.com/ai/latest/docs/tools/tool-approval)

```ts
const params = await chatParamsFromRequest(request)
const stream = chat({
  stream: true,
  adapter: createOllamaChat('qwen3:8b', 'http://127.0.0.1:4423'),
  messages: params.messages,
  threadId: params.threadId,
  runId: params.runId,
  parentRunId: params.parentRunId,
  ...(params.resume ? { resume: params.resume } : {}),
  tools: [saveReleaseDraft],
})
return toServerSentEventsResponse(stream)
```

React에서는 `tool-approval`인 항목의 `originalArgs.markdown`을 보여줍니다. `canResolve`가 참이고 `resuming`이 거짓일 때만 버튼을 활성화합니다. 이 버전 조합에서는 승인·거절에 별도 옵션이 없어도 `resolveInterrupt`에 두 번째 인자로 `undefined`를 넘겨 타입 검사를 통과했습니다. 예전 글에 보이는 `addToolApprovalResponse`는 이전 버전 API입니다. [인터럽트 마이그레이션](https://tanstack.com/ai/latest/docs/interrupts/migration)

```tsx
const { interrupts, resuming } = useChat({
  connection: approvalConnection,
  threadId: 'release-approval',
  tools: [saveReleaseDraftClient],
})
const approvals = interrupts.filter((entry) => entry.kind === 'tool-approval')

// Inside the return tree
{approvals.map((approval) => (
  <div key={approval.id}>
    <pre>{approval.originalArgs.markdown}</pre>
    <button disabled={!approval.canResolve || resuming}
      onClick={() => void approval.resolveInterrupt(true, undefined)}>
      Approve &amp; save
    </button>
    <button disabled={!approval.canResolve || resuming}
      onClick={() => void approval.resolveInterrupt(false, undefined)}>
      Deny
    </button>
  </div>
))}
```

`approvalConnection`은 컴포넌트 바깥에서 `fetchServerSentEvents('/api/approval')`로 만들었습니다. Chrome에서 승인 버튼을 한 번 눌렀을 때는 처음에 `{ approved: true }`를 보냈고, 브라우저에서 쓰기를 마친 뒤 `{ saved: true }`로 다시 요청했습니다. 거절했을 때는 `{ approved: false }`를 보낸 뒤 서버가 거절을 도구 결과로 기록했습니다. 두 재개 요청은 사용자 결정과 브라우저 함수의 실행 결과에 각각 대응합니다.

## Chrome에서 승인·거절과 저장값 대조하기

![모의 모델이 제안한 Markdown과 저장 슬롯에 초안이 없다는 메시지가 표시된 승인 화면](/assets/images/2026-12-01/tanstack-ai-approval-pending.webp)
_그림 1. 모의 응답으로 받은 초안이 카드에 먼저 나타났습니다. 이 예제에서 사용하는 저장 슬롯은 비어 있습니다._

![승인 후 브라우저 저장소에 제안 카드와 동일한 Jekyll 릴리스 초안이 표시된 React 화면](/assets/images/2026-12-01/tanstack-ai-approval-saved.webp)
_그림 2. 승인 후 미리보기에 있던 본문이 저장 영역에 나타납니다._

![거절 후 저장 영역에 기존 값 유지 문구가 보이고 아래에는 초안을 저장하지 않았다고 표시된 화면](/assets/images/2026-12-01/tanstack-ai-approval-denied.webp)
_그림 3. 거절하자 저장 영역에 ‘Existing draft left unchanged.’가 나타났고, 아래에는 ‘The draft was not saved.’가 표시됐습니다._

| Chrome에서 재현한 상황 | 확인한 결과 |
| --- | --- |
| 빈 슬롯에서 승인 대기 | 카드에 본문이 보이고 저장값은 `null`이었습니다. |
| 승인 | 미리보기와 같은 문자열을 한 번 저장했습니다. 저장값은 새로고침 후에도 남았습니다. |
| 기존 값이 있는 상태에서 거절 | 기존 값이 유지됐습니다. 모의 서버에 전달된 도구 결과는 `User declined tool execution`이었습니다. |
| 승인 후 `setItem` 예외를 주입 | 결과는 `{ saved: false }`였고 기존 값이 유지됐습니다. |
| 대기 중 새로고침 | 저장값은 남았고 승인 카드는 사라졌습니다. 대화 영속성을 설정하지 않은 예제의 결과입니다. |

## 정리

- 승인 카드에는 사용자가 동의할 실제 인자를 표시합니다. 저장 결과는 도구 함수가 반환한 값과 저장소에서 확인합니다.
- 브라우저에서 처리한 승인과 도구 실행 결과는 별도의 상태입니다. 저장 실패도 실행 결과로 다룹니다.
- 브라우저 밖의 데이터에 쓰는 기능으로 바꿀 때는 [사람의 승인](/posts/human-in-the-loop-hitl-and-agent-safety/)과 서버의 접근 권한을 각각 확인합니다.
