---
title: "TanStack AI 도구 정의와 인터럽트 기반 서버 실행 승인 구현"
description: "TanStack AI v1.11.0의 toolDefinition과 AG-UI server-tool-approval 인터럽트로 주문 환불 서버 도구 실행을 승인 전까지 차단하고 재개하는 방법을 정리합니다."
date: 2026-10-21 10:00:00 +0900
tags: [ai, react, nextjs, typescript, tool-calling]
alt_url: /en/posts/tanstack-ai-tool-definition-interrupt-approval/
mermaid: true
image:
  path: /assets/images/2026-10-21/tanstack-ai-refund-approval-pending.webp
  alt: "TanStack AI server-tool-approval 인터럽트로 주문 ORD-2026-4091 환불 실행이 승인 대기 중인 운영 콘솔 화면"
---

> LLM이 환불·삭제·권한 변경 같은 서버 도구를 곧바로 실행하면 프롬프트 오해나 인자 오입력 한 번으로 원장 데이터가 바뀝니다. TanStack AI v1.11.0의 `toolDefinition({ needsApproval: true })`와 AG-UI `server-tool-approval` 인터럽트를 연결하면, 운영자가 명시적으로 승인할 때까지 서버 핸들러 호출을 `0`회로 차단할 수 있습니다.

> 본 글의 코드와 검증은 Node.js `v22.23.3`, Next.js `15.5.29`, React `19.3.1`, TypeScript `5.9.3`, `@tanstack/ai@1.11.0`, `@tanstack/ai-react@1.3.0`, `@tanstack/ai-ollama@1.1.1`, `zod@4.6.7` 환경에서 확인했습니다. 실제 로컬 Ollama `0.40.18`(`qwen2.5:1.5b`)으로 `issue_order_refund` 도구 호출과 `server-tool-approval` 인터럽트 발생을 사전 확인했고, 승인·거절·재개 누락·새로고침 비교 매트릭스와 화면 캡처는 동일한 `@tanstack/ai-ollama` 어댑터를 경유하는 로컬 Ollama 호환 결정적 Mock 서버(`127.0.0.1:11439`)로 조건을 고정해 측정했습니다.
{: .prompt-info }

## 민감한 서버 도구에 승인 경계가 필요한 이유와 1.x 인터럽트 변화

운영 콘솔에 AI 어시스턴트를 붙일 때 조회 도구와 상태 변경 도구는 실행 경계가 달라야 합니다. 주문 내역 조회는 모델이 바로 호출해도 되지만, `ORD-2026-4091` 주문에 대해 `45,000 KRW` 환불을 실행하는 도구는 모델의 판단만으로 결제 원장을 갱신하면 안 됩니다. 모델이 도구를 호출하려는 시점에 실행을 멈추고, 사람이 주문번호·금액·사유를 눈으로 확인한 뒤 승인 또는 거절해야 합니다.

TanStack AI 0.x 시절에는 `useChat`이 반환하는 `addToolApprovalResponse`를 호출해 승인을 처리했습니다. 하지만 1.x에서 AG-UI 기반 인터럽트 프로토콜로 구조가 바뀌면서 `@tanstack/ai-react@1.3.0`의 `UseChatReturn`에서 `addToolApprovalResponse`가 완전히 제거되었습니다. 대신 `interrupts`, `interruptErrors`, `resuming`, `resolveInterrupts`가 제공되며, 개별 인터럽트 객체의 `interrupt.resolveInterrupt(true)` 또는 `interrupt.resolveInterrupt(false)`로 재개 요청을 보냅니다.

서버 측에서도 변화가 생겼습니다. `chat()`과 `useChat()` 모두 `conversationId` 대신 `threadId`가 필수가 되었고, 클라이언트가 인터럽트를 해결할 때 보내는 `parentRunId`와 `resume` 배열을 서버 Route Handler가 `chat()`에 그대로 넘겨야 일시 정지된 도구 실행이 이어집니다.

```mermaid
flowchart TD
    A["운영자 환불 요청 전송"] --> B["서버 chat() 모델 호출"]
    B --> C["needsApproval 도구 감지 및 일시 정지"]
    C --> D["React interrupts에 server-tool-approval 표시"]
    D -->|"resolveInterrupt(true)"| E["parentRunId·resume으로 .server() 1회 실행"]
    D -->|"resolveInterrupt(false)"| F["핸들러 0회 유지 및 거절 결과 전달"]
```

도구 실행 위치와 승인 경계는 작업 성격에 따라 나누어 선택해야 합니다.

| 도구 유형 | 실행 위치 | 인터럽트 `kind` | 적합한 작업 |
| :--- | :--- | :--- | :--- |
| `.server()` + `needsApproval: true` | 서버 Route Handler | `server-tool-approval` | 환불, 계정 정지, DB 상태 변경, 외부 결제 API 호출 |
| `.client()` + `needsApproval: true` | 브라우저 (`useChat({ tools })`) | `tool-approval` | 로컬 파일 다운로드 트리거, 브라우저 상태 일괄 변경 |
| `.server()` (`needsApproval` 미설정) | 서버 Route Handler | 없음 (즉시 실행) | 읽기 전용 주문 조회, 로그 검색, 멱등성 계산 |

반대로 모든 도구에 `needsApproval: true`를 붙이는 것은 좋지 않습니다. 읽기 전용 조회나 자동 배치 워크플로우에 승인 인터럽트를 걸면 매 단계마다 사람 입력을 기다리느라 지연과 피로가 커집니다. 외부 부작용이 없거나 즉시 되돌릴 수 있는 조회 도구는 승인 없이 실행하고, 금전·권한·삭제처럼 되돌리기 어려운 서버 쓰기 도구에만 승인 경계를 두는 편이 적절합니다.

## toolDefinition과 needsApproval로 환불 도구 선언하기

TanStack AI의 `toolDefinition`은 도구의 이름, 설명, 입력·출력 Zod 스키마, 승인 여부를 한곳에 정의합니다. 이 정의를 공유 모듈(`src/lib/refund-tool.ts`)에 두면 서버에서 `.server()`로 실제 핸들러를 바인딩할 때 입력 타입과 반환 타입이 자동으로 추론됩니다.

```ts
// src/lib/refund-tool.ts
import { toolDefinition } from '@tanstack/ai'
import { z } from 'zod'

export const issueOrderRefundDef = toolDefinition({
  name: 'issue_order_refund',
  description:
    'Issue a refund for an existing customer order after explicit operator approval.',
  inputSchema: z.object({
    orderId: z.string().describe('Order identifier such as ORD-2026-4091'),
    amount: z.number().int().positive().describe('Refund amount in KRW'),
    reason: z.string().min(2).describe('Reason for issuing the refund'),
  }),
  outputSchema: z.object({
    orderId: z.string(),
    status: z.enum(['REFUNDED']),
    refundedAmount: z.number().int(),
    processedAt: z.string(),
  }),
  needsApproval: true,
})
```

핵심은 마지막 줄의 `needsApproval: true`입니다. 이 옵션이 켜져 있으면 모델이 `issue_order_refund` 호출을 반환하더라도 `@tanstack/ai` 런타임이 `.server()` 콜백을 즉시 실행하지 않고, 현재 실행(`runId`)을 인터럽트 상태로 멈춘 뒤 승인 요청 이벤트를 SSE로 내려보냅니다.

검증용 서버 원장(`src/lib/order-ledger.ts`)에는 초기 상태가 `PAID`, `refundedAmount: 0`, `handlerCalls: 0`인 주문 `ORD-2026-4091`(`45,000 KRW`)을 두고, `executeRefund()`가 호출될 때마다 `handlerCalls`를 `1` 증가시키고 상태를 `REFUNDED`로 바꾸도록 구성했습니다. 이렇게 하면 승인 전·승인 후·거절 시 서버 핸들러가 실제로 실행되었는지 숫자로 바로 확인할 수 있습니다.

## Route Handler에서 parentRunId와 resume으로 실행 재개하기

서버 Route Handler(`src/app/api/refund/route.ts`)에서는 `issueOrderRefundDef.server(...)`로 서버 전용 핸들러를 만들고, `chatParamsFromRequest(request)`로 AG-UI 요청 본문을 파싱합니다. 이때 잘못된 요청 본문이 들어오면 `chatParamsFromRequest`가 `Response` 인스턴스를 던지므로 `err instanceof Response`를 그대로 반환하면 HTTP 400 응답으로 정리됩니다.

가장 중요한 지점은 `chat()` 호출 시 `threadId`, `runId`와 함께 `parentRunId`, `resume`을 빠짐없이 전달하는 것입니다.

```ts
// src/app/api/refund/route.ts
import {
  chat,
  chatParamsFromRequest,
  toServerSentEventsResponse,
} from '@tanstack/ai'
import { createOllamaChat } from '@tanstack/ai-ollama'
import { issueOrderRefundDef } from '@/lib/refund-tool'
import { executeRefund } from '@/lib/order-ledger'

export const runtime = 'nodejs'
export const dynamic = 'force-dynamic'

const issueOrderRefundServer = issueOrderRefundDef.server(async (input) => {
  return executeRefund(input)
})

export async function POST(request: Request) {
  let params: Awaited<ReturnType<typeof chatParamsFromRequest>>
  try {
    params = await chatParamsFromRequest(request)
  } catch (err) {
    if (err instanceof Response) {
      return err
    }
    throw err
  }

  const stream = chat({
    adapter: createOllamaChat('qwen2.5:1.5b', 'http://127.0.0.1:11434'),
    messages: params.messages,
    threadId: params.threadId,
    runId: params.runId,
    parentRunId: params.parentRunId,
    resume: params.resume,
    tools: [issueOrderRefundServer],
    systemPrompts: [
      'You are an internal order operations assistant.',
      'When the operator asks to refund an order, you MUST call the issue_order_refund tool with the exact orderId, integer amount, and reason.',
      'After the tool either succeeds or is denied by the operator, reply concisely in English summarizing the outcome.',
    ],
    stream: true,
  })

  return toServerSentEventsResponse(stream, {
    headers: { 'X-Accel-Buffering': 'no' },
  })
}
```

위 코드는 기본 로컬 Ollama(`http://127.0.0.1:11434`, `qwen2.5:1.5b`) 기준으로 발췌했습니다. 실험 검증 코드에서는 URL 쿼리 파라미터(`host`, `model`, `omitResume`)를 추가로 읽어 로컬 Mock 서버와 `resume` 누락 시나리오를 같은 라우트에서 대조했습니다.

> `chat()`에 `parentRunId`와 `resume`을 넘기지 않으면 승인 버튼을 눌러도 서버 핸들러가 실행되지 않습니다. 실제 실험(`omitResume=1`)에서는 오류 배너 없이 `handlerCalls: 0`, `PAID` 상태가 유지된 채 모델이 도구 호출을 다시 요청해 승인 카드가 반복 표시되었습니다.
{: .prompt-warning }

## React useChat의 interrupts로 승인·거절 카드 구현하기

클라이언트 페이지(`src/app/refund-console/page.tsx`)에서는 `fetchServerSentEvents('/api/refund')`를 `useChat`에 연결하고 `interrupts`와 `resuming` 상태를 구독합니다.

여기서 실무에서 가장 먼저 부딪히는 타입 함정이 하나 있습니다. 클라이언트 `useChat`에 `tools` 옵션을 넘기지 않고 서버 전용 도구(`.server()`)만 승인하는 구성에서는 `interrupt.kind`가 `'tool-approval'`이 아니라 **`'server-tool-approval'`**(`ServerToolApprovalInterrupt`)입니다. 실제로 클라이언트 `tools` 없이 `item.kind === 'tool-approval'`을 작성하면 TypeScript 컴파일러가 `TS2367` 오류를 내며 빌드를 막습니다. `'tool-approval'`은 클라이언트 `tools`에 등록된 도구를 승인할 때만 사용됩니다.

```tsx
// src/app/refund-console/page.tsx (핵심 발췌)
'use client'

import { useMemo } from 'react'
import { fetchServerSentEvents, useChat } from '@tanstack/ai-react'

export function RefundApprovalPanel() {
  const connection = useMemo(() => fetchServerSentEvents('/api/refund'), [])

  const { interrupts, resuming, sendMessage, isLoading, error } = useChat({
    threadId: 'refund-console-thread',
    connection,
  })

  // 서버 전용 승인 도구는 kind가 'server-tool-approval'입니다.
  const approvalInterrupts = interrupts.filter(
    (item) => item.kind === 'server-tool-approval',
  )

  return (
    <div>
      {approvalInterrupts.map((interrupt) => (
        <div key={interrupt.id}>
          <strong>Approval Required: {interrupt.toolName}</strong>
          <pre>{JSON.stringify(interrupt.originalArgs ?? {}, null, 2)}</pre>
          <button
            type="button"
            disabled={!interrupt.canResolve || resuming}
            onClick={() => interrupt.resolveInterrupt(true)}
          >
            Approve Refund
          </button>
          <button
            type="button"
            disabled={!interrupt.canResolve || resuming}
            onClick={() => interrupt.resolveInterrupt(false)}
          >
            Deny Refund
          </button>
        </div>
      ))}
    </div>
  )
}
```

`@tanstack/ai-react@1.3.0` 기준으로 `interrupt.resolveInterrupt(true)`와 `interrupt.resolveInterrupt(false)`는 단일 불리언 인자만으로 타입 오류 없이 호출됩니다(`npx tsc --noEmit` 통과). 버튼 비활성화 조건에 `!interrupt.canResolve || resuming`을 함께 넣어두면 재개 요청이 서버로 날아가는 도중 운영자가 승인 버튼을 중복 클릭하는 상황을 막을 수 있습니다.

## 승인 대기·승인·거절·새로고침 상태 전이 검증

먼저 실제 로컬 Ollama `0.40.18`(`qwen2.5:1.5b`)에 `"Process a 45000 KRW refund for order ORD-2026-4091 due to shipping delay."` 요청을 보내 도구 호출 자체를 확인했습니다. 모델은 `{"amount": 45000, "orderId": "ORD-2026-4091", "reason": "shipping delay"}` 인자로 `issue_order_refund` 호출을 네이티브로 생성했고, `kind: server-tool-approval` 카드가 표시된 시점에 서버 원장은 `PAID`, `handlerCalls: 0`을 유지했습니다.

이어서 승인·거절·`resume` 누락·새로고침 4가지 분기를 동일한 도구 인자 조건으로 대조하기 위해, `@tanstack/ai-ollama`의 `createOllamaChat` 어댑터를 그대로 둔 채 로컬 Ollama 호환 결정적 Mock 서버(`127.0.0.1:11439`)로 매트릭스를 실행했습니다.

| 검증 시나리오 | 클라이언트 동작 | 서버 원장 상태 | `handlerCalls` | 환불 금액 | 관찰된 화면 및 결과 |
| :--- | :--- | :--- | :---: | :---: | :--- |
| 승인 대기 | 환불 요청 전송 직후 | `PAID` | `0` | `0 KRW` | `kind: server-tool-approval` 카드 및 인자 표시, 실행 일시 정지 |
| 승인 실행 | `resolveInterrupt(true)` | `REFUNDED` | `1` | `45,000 KRW` | `parentRunId`·`resume` 전송 후 `.server()` 1회 실행 및 완료 요약 |
| 거절 처리 | `resolveInterrupt(false)` | `PAID` | `0` | `0 KRW` | 핸들러 미실행, 거절 결과가 모델에 전달되어 거절 안내 응답 생성 |
| `resume` 누락 | 서버 `parentRunId`/`resume` 미전달 | `PAID` | `0` | `0 KRW` | 오류 없이 핸들러 미실행, 모델이 도구를 재호출해 승인 카드 반복(`1`개 유지) |
| 대기 중 새로고침 | 승인 전 브라우저 새로고침 | `PAID` | `0` | `0 KRW` | 영속성 미설정 시 승인 카드 소멸(`1 → 0`), 서버 원장은 안전하게 유지 |

승인 대기 시점 화면에서는 오른쪽에 `Approval Required: issue_order_refund` 카드와 `kind: server-tool-approval` 배지가 뜨지만, 왼쪽 서버 원장은 여전히 `PAID`와 `Server Handler Calls: 0`을 유지합니다.

![TanStack AI server-tool-approval 인터럽트로 주문 ORD-2026-4091 환불 실행이 승인 대기 중인 운영 콘솔 화면](/assets/images/2026-10-21/tanstack-ai-refund-approval-pending.webp)
_그림 1. `@tanstack/ai-ollama` 경유 로컬 결정적 Mock 환경에서 확인한 승인 대기 상태 (`interrupts: 1`, `kind: server-tool-approval`, 원장 `PAID`, `Server Handler Calls: 0`)._

`Approve Refund` 버튼을 누르면 클라이언트가 `/api/refund`로 아래와 같은 재개 페이로드를 전송합니다.

```json
{
  "parentRunId": "run-1796220193338-0m54e1",
  "resume": [
    {
      "interruptId": "approval_issue_order_refund-1796220193372-06ie1n1cs93o",
      "payload": {
        "approved": true
      },
      "status": "resolved"
    }
  ]
}
```

서버가 이 `parentRunId`와 `resume`을 `chat()`에 전달하면 `.server()` 핸들러가 정확히 `1`회 실행되어 원장이 `REFUNDED`(`45,000 KRW`)로 바뀌고, 도구 실행 결과를 받은 모델이 최종 요약을 스트리밍합니다.

![승인 클릭 후 서버 핸들러가 1회 실행되어 주문 ORD-2026-4091이 REFUNDED로 변경된 운영 콘솔 화면](/assets/images/2026-10-21/tanstack-ai-refund-approved.webp)
_그림 2. `resolveInterrupt(true)` 호출 후 `Server Handler Calls: 1`, `Ledger Status: REFUNDED`, `Refunded Amount: 45,000 KRW`로 갱신된 화면._

반대로 `Deny Refund`를 누르면 `payload: { "approved": false }`가 전달됩니다. 이때 서버 핸들러는 한 번도 호출되지 않고(`0`회), 원장은 `PAID`와 `0 KRW` 상태를 그대로 유지한 채 거절 사실이 모델에 전달되어 후속 안내 메시지가 출력됩니다.

![거절 클릭 후 서버 핸들러가 0회를 유지하고 주문 ORD-2026-4091이 PAID 상태로 남은 운영 콘솔 화면](/assets/images/2026-10-21/tanstack-ai-refund-denied.webp)
_그림 3. `resolveInterrupt(false)` 호출 후 `Server Handler Calls: 0`, `Ledger Status: PAID`, `Refunded Amount: 0 KRW`가 유지된 화면._

## 운영 적용 전 점검 항목

인터럽트 기반 승인 흐름은 클라이언트 UI에서 "실수로 실행되는 것"을 막는 장치이지, 서버 보안 경계 자체를 대체하지 않습니다. 프로덕션 운영 콘솔에 적용할 때는 아래 네 가지를 함께 확인해야 합니다.

- **서버 핸들러 내부의 권한·정책 재검증**: 클라이언트가 `approved: true` 재개 요청을 위조하거나 권한 없는 계정이 요청을 보낼 수 있으므로, `.server()` 핸들러 진입 시 세션의 운영자 권한, 환불 한도, 대상 주문의 현재 상태(`PAID` 여부)를 서버에서 다시 검증해야 합니다.
- **멱등성 키(Idempotency Key) 적용**: 네트워크 재시도나 다중 탭 클릭으로 재개 요청이 중복 도달해도 실제 PG 환불이 두 번 일어나지 않도록 `orderId` 또는 `interruptId` 기반 멱등성 제약(DB 유니크 키 등)을 걸어야 합니다.
- **새로고침 복구를 위한 채팅 영속성 구성**: 기본 인메모리 상태에서는 승인 대기 중 페이지를 새로고침하면 `interrupts` 카드가 `1 → 0`으로 사라집니다. 원장이 멋대로 바뀌지는 않지만 승인 대기열을 복구해야 하는 업무라면 TanStack AI의 Chat Persistence(DB/Redis 저장소)를 함께 구성해야 합니다.
- **프록시 버퍼링 해제와 인터럽트 `kind` 구분**: Nginx 등 리버스 프록시 뒤에서 SSE 재개 응답이 지연되지 않도록 `X-Accel-Buffering: no`를 설정하고, 서버 전용 도구는 `'server-tool-approval'`, 클라이언트 등록 도구는 `'tool-approval'`로 필터 조건을 정확히 맞춰야 합니다.

## 참고 자료

{% linkpreview "https://tanstack.com/ai/latest/docs/tools/tool-approval" %}

{% linkpreview "https://tanstack.com/ai/latest/docs/interrupts/migration" %}

{% linkpreview "https://tanstack.com/ai/latest/docs/persistence/chat-persistence" %}
