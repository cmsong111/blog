---
title: "TanStack AI와 Zod로 React 구조화 출력 스트리밍 구현하기"
description: "TanStack AI v1.11.0과 Zod 4 outputSchema로 React 구조화 출력을 구성하고, 로컬 Ollama의 partial·final 일괄 방출 거동과 스키마 위반·잘린 JSON 실패 경계를 실측합니다."
date: 2026-10-24 10:00:00 +0900
tags: [ai, react, typescript, structured-output, ollama]
alt_url: /en/posts/tanstack-ai-zod-structured-output-streaming/
mermaid: true
image:
  path: /assets/images/2026-10-24/tanstack-ai-triage-structured-final.webp
  alt: TanStack AI와 Zod BugTriageSchema로 로컬 Ollama qwen2.5:1.5b 응답을 구조화해 final 검증을 통과한 React 대시보드 화면
---

> LLM 응답을 React 카드나 폼에 바인딩할 때 프롬프트로 JSON을 지시하고 직접 `JSON.parse`하면 마크다운 코드펜스나 enum 불일치에서 파싱이 쉽게 깨집니다. TanStack AI v1.11.0과 Zod 4의 `outputSchema`를 버그 리포트 자동 분류 대시보드에 적용해 로컬 Ollama `qwen2.5:1.5b`의 `partial`·`final` 동작과 스키마 위반·잘린 JSON 실패 경계를 직접 확인했습니다.

> 본 문서는 Node.js `v22.23.3`, Next.js `15.5.29`, React `19.3.1`, `@tanstack/ai@1.11.0`, `@tanstack/ai-react@1.3.0`, `@tanstack/ai-ollama@1.1.1`, `zod@4.6.7`, 로컬 Ollama `0.40.18`(`qwen2.5:1.5b`) 환경에서 확인한 결과를 기준으로 작성했습니다.
{: .prompt-info }

## 프롬프트 JSON 지시 대신 outputSchema를 쓰는 이유

운영 채널에 올라온 비정형 장애 제보를 심각도(`P0`~`P3`), 영향 서비스, 요약, 재현 단계, 담당 팀 카드로 정리하는 대시보드를 만들 때 가장 흔한 구현은 시스템 프롬프트에 "JSON만 출력하라"고 적고 클라이언트에서 `JSON.parse`를 호출하는 방식입니다. 이 방식은 응답 앞뒤에 `json` 마크다운 코드펜스가 붙거나, 허용하지 않은 enum 값이 들어오거나, 토큰 한도로 JSON이 중간에 끊길 때마다 별도 정규식과 방어 코드를 덧대야 합니다.

TanStack AI의 `outputSchema`는 Zod 스키마를 서버 `chat()`과 클라이언트 `useChat()` 양쪽에 공유해 이 경계를 라이브러리 계층으로 끌어올립니다. 서버에서는 스키마를 JSON Schema로 변환해 모델 어댑터에 전달하고 완료 시점에 Zod 검증을 수행하며, React 훅에서는 진행 중 상태인 `partial`(`DeepPartial<T>`)과 검증을 통과한 `final`(`T | null`)을 분리해 노출합니다.

| 구현 방식 | 타입 안전성 | 파싱·검증 책임 | 스트리밍 프리뷰 | 적합한 상황 |
| :--- | :--- | :--- | :--- | :--- |
| 프롬프트 지시 + 수동 `JSON.parse` | 런타임 캐스팅 의존 | 개발자가 코드펜스 제거·검증 직접 구현 | 부분 JSON 파서 별도 필요 | 프로토타입, 자유 형식 텍스트 혼합 |
| 일반 텍스트 SSE 스트리밍 | 문자열(`string`) | 없음 | 토큰 단위 즉시 표시 | 채팅 답변, 요약 문서, 코드 설명 |
| `chat` + `useChat({ outputSchema })` | Zod 스키마에서 `DeepPartial<T>` / `T` 추론 | 어댑터 제약 + 서버 Zod 검증 | `partial` 프리뷰 + `final` 확정 분리 | 분류 카드, 폼 자동 채우기, 티켓 초안 생성 |

모든 LLM 화면에 `outputSchema`가 맞는 것은 아닙니다. 자유로운 서술형 답변이나 길이가 일정하지 않은 마크다운 리포트처럼 사용자가 읽는 즉시 텍스트가 흘러나와야 하는 화면에는 일반 텍스트 스트리밍이 낫습니다. 특히 아래에서 확인하겠지만 로컬 Ollama 어댑터는 구조화 출력 시 응답 완료까지 토큰을 점진 방출하지 않으므로, 긴 문서를 생성하면서 체감 대기 시간을 줄여야 하는 용도에는 `outputSchema`를 피하는 편이 맞습니다.

## 공유 Zod 스키마와 서버 chat({ outputSchema }) 구성

먼저 서버 Route Handler와 React 컴포넌트가 동일하게 참조할 `BugTriageSchema`를 공유 모듈에 정의합니다. 심각도와 담당 팀은 `z.enum`으로 허용 집합을 고정하고, 재현 단계는 최소 1개 이상의 문자열 배열로 제한합니다.

```typescript
// src/lib/bug-triage-schema.ts
import { z } from 'zod'

export const BugTriageSchema = z.object({
  severity: z.enum(['P0', 'P1', 'P2', 'P3']),
  service: z.string().min(1),
  summary: z.string().min(5),
  reproductionSteps: z.array(z.string().min(1)).min(1),
  suggestedTeam: z.enum(['payments', 'checkout', 'platform', 'mobile-web']),
})

export type BugTriage = z.infer<typeof BugTriageSchema>
```

Next.js App Router Route Handler에서는 `chatParamsFromRequest(request)`로 AG-UI 요청 본문을 파싱한 뒤 `chat()`에 `outputSchema: BugTriageSchema`와 `stream: true`를 넘깁니다. `@tanstack/ai@1.11.0`에서는 `threadId` 전달이 필수이며, 잘못된 요청 본문일 때 `chatParamsFromRequest`가 던지는 `Response` 인스턴스를 그대로 반환해 HTTP 400으로 마무리합니다.

```typescript
// src/app/api/triage/route.ts
import {
  chat,
  chatParamsFromRequest,
  toServerSentEventsResponse,
} from '@tanstack/ai'
import { createOllamaChat } from '@tanstack/ai-ollama'
import { BugTriageSchema } from '@/lib/bug-triage-schema'

export const runtime = 'nodejs'
export const dynamic = 'force-dynamic'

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
    outputSchema: BugTriageSchema,
    systemPrompts: [
      'You are an incident triage classifier.',
      'Return ONLY a JSON object matching the exact schema with severity (P0/P1/P2/P3), service, summary, reproductionSteps (array of strings), and suggestedTeam (payments/checkout/platform/mobile-web).',
    ],
    stream: true,
  })

  return toServerSentEventsResponse(stream, {
    headers: { 'X-Accel-Buffering': 'no' },
  })
}
```

이 구성에서 요청이 어댑터와 Zod 검증을 거쳐 React 상태로 도달하는 흐름은 다음과 같습니다.

```mermaid
flowchart TD
    A["React useChat(outputSchema)"] -->|"POST /api/triage"| B["chat(outputSchema, stream: true)"]
    B -->|"JSON Schema 변환"| C["OllamaTextAdapter.structuredOutput"]
    C -->|"stream: false + format"| D["Zod 서버 검증"]
    D -->|"성공"| E["partial + final 확정"]
    D -->|"실패 / 잘림"| F["error 노출, final: null"]
```

## React useChat에서 partial과 final 분리하기

클라이언트에서는 `useChat`에 같은 `BugTriageSchema`와 `threadId`를 넘겨 `partial`, `final`, `isLoading`, `error`를 받습니다. 핵심은 화면 표시용 데이터(`display`)와 실제 저장·제출 액션의 활성화 조건을 분리하는 것입니다.

```tsx
// src/app/bug-triage/page.tsx (핵심 발췌)
'use client'

import { useMemo, useState } from 'react'
import { fetchServerSentEvents, useChat } from '@tanstack/ai-react'
import { BugTriageSchema } from '@/lib/bug-triage-schema'

export default function BugTriagePanel() {
  const [report, setReport] = useState('')
  const connection = useMemo(() => fetchServerSentEvents('/api/triage'), [])

  const { sendMessage, partial, final, isLoading, error, clear } = useChat({
    threadId: 'bug-triage-thread',
    connection,
    outputSchema: BugTriageSchema,
  })

  const display = final ?? partial ?? {}

  const handleRun = async () => {
    clear()
    await sendMessage(report)
  }

  return (
    <section>
      <textarea value={report} onChange={(e) => setReport(e.target.value)} />
      <button type="button" onClick={handleRun} disabled={isLoading || !report.trim()}>
        Classify Report
      </button>
      <button type="button" disabled={!final}>
        Create Incident Ticket (Requires final)
      </button>

      {error && <div role="alert">{error.message}</div>}

      <dl>
        <dt>Severity</dt>
        <dd>{display.severity ?? '—'}</dd>
        <dt>Affected Service</dt>
        <dd>{display.service ?? '—'}</dd>
        <dt>Suggested Team</dt>
        <dd>{display.suggestedTeam ?? '—'}</dd>
      </dl>
    </section>
  )
}
```

읽기 전용 프리뷰 영역은 `final ?? partial ?? {}`로 렌더링하되, 실제 인시던트 티켓을 생성하는 `Create Incident Ticket` 버튼은 `disabled={!final}`로 잠급니다. `partial`은 검증이 끝나지 않은 임시 스냅샷이므로 DB 저장이나 외부 API 호출의 입력으로 바로 넘기면 안 됩니다.

## 로컬 Ollama 실측 결과와 어댑터 내부 동작

실제 로컬 Ollama `0.40.18`(`qwen2.5:1.5b`, `http://127.0.0.1:11434`)을 대상으로 iOS Safari 18 결제 완료 후 영수증 PDF 다운로드 시 HTTP 502와 리다이렉트 루프가 발생하는 버그 제보를 전송해 보았습니다.

![TanStack AI와 Zod BugTriageSchema로 로컬 Ollama qwen2.5:1.5b 응답을 구조화해 final 검증을 통과한 React 대시보드 화면](/assets/images/2026-10-24/tanstack-ai-triage-structured-final.webp)
_그림 1. 실제 로컬 Ollama `qwen2.5:1.5b` 호출 결과. `Schema Verified (final)`, `safeParse: true`, `partial updates: 1`과 함께 `821ms`에 5개 필드가 채워지고 저장 버튼이 활성화되었습니다._

수동 `JSON.parse` 코드 없이 `BugTriageSchema.safeParse(final).success === true`를 만족하는 객체가 완성되었습니다. 반환된 값은 `severity: "P3"`, `service: "Checkout"`, `suggestedTeam: "checkout"`, `summary: "HTTP 502 Bad Gateway during PDF receipt download in iOS Safari"`, 그리고 3단계 재현 절차 배열이었습니다.

여기서 두 가지 사실을 분리해서 보아야 합니다.

1. **스키마 준수와 분류 품질은 별개입니다.** 모바일 결제 완료의 약 14%에 영향을 주는 502 장애를 소형 모델(`qwen2.5:1.5b`)이 `P3`로 분류했습니다. `outputSchema`가 보장하는 것은 필드의 형태와 enum 집합 준수이지, 도메인 심각도 판단의 정확도가 아닙니다. 운영 분류 정확도가 중요하다면 더 큰 모델이나 명확한 심각도 기준표(few-shot 예시 포함)를 시스템 프롬프트에 넣어야 합니다.
2. **`@tanstack/ai-ollama@1.1.1`에서는 토큰 단위 점진 갱신이 일어나지 않습니다.** 화면 하단의 `Stream Telemetry`를 보면 `partial` 스냅샷이 `821ms` 시점에 딱 1회 기록되었고, 그 스냅샷에 5개 키(`severity`, `service`, `summary`, `reproductionSteps`, `suggestedTeam`)가 모두 들어 있으며 `final`도 같은 `821ms`에 확정되었습니다.

이유는 `@tanstack/ai-ollama@1.1.1`의 `OllamaTextAdapter.structuredOutput()` 구현(`dist/esm/adapters/text.js`)에 있습니다.

```javascript
// node_modules/@tanstack/ai-ollama/dist/esm/adapters/text.js (148~155행 발췌)
const response = await this.clientFor(chatOptions).chat({
  ...mappedOptions,
  stream: false,
  format: outputSchema
});
usage = buildOllamaUsage(response);
if (response.done_reason === "length") {
  throw new Error(
    "ollama.structuredOutput: the response was cut off because the maximum token limit was reached (done_reason=length); raise modelOptions.options.num_predict"
  );
}
```

서버에서 `chat({ outputSchema, stream: true })`로 호출하더라도 Ollama 어댑터의 `structuredOutput()` 경로는 내부적으로 Ollama `/api/chat`에 `stream: false`와 `format: outputSchema`를 전달합니다. 완성된 JSON 문자열을 한 번에 받아 `JSON.parse`한 뒤 상위 계층으로 넘기기 때문에, 브라우저에는 완료 시점에 `partial` 1회와 `final`이 동시에 도착합니다. 따라서 로컬 Ollama 환경에서 구조화 출력을 쓸 때는 필드별 점진 타이핑 애니메이션을 기대하기보다 로딩 스켈레톤을 보여주고, `final` 확정 시 카드를 전환하는 UI가 더 자연스럽습니다.

## 스키마 위반과 잘린 JSON 실패 경계 검증

정상 경로와 달리 스키마 위반이나 토큰 절단은 실제 모델에서 매번 결정적으로 재현하기 어렵습니다. 실패 경계 확인을 위해 `@tanstack/ai-ollama`의 `createOllamaChat` 어댑터는 그대로 유지하고 대상 호스트만 로컬 Ollama 호환 Mock 서버(`http://127.0.0.1:11439`)로 돌려 두 가지 비정상 응답을 주입했습니다.

![허용되지 않은 severity enum CRITICAL 응답 시 partial에 임시 표시된 뒤 서버 Zod 검증 오류로 final이 null을 유지하고 저장 버튼이 비활성화된 화면](/assets/images/2026-10-24/tanstack-ai-triage-schema-error.webp)
_그림 2. 로컬 Ollama 호환 Mock(`:11439`)으로 허용되지 않은 `severity: "CRITICAL"` 응답을 주입한 화면. `partial updates: 1`(`15ms`) 이후 서버 Zod 검증 오류로 `final: null`, `safeParse: false`, 저장 버튼 비활성화가 유지됩니다._

두 실패 케이스에서 관찰된 상태 차이는 다음과 같습니다.

| 실패 시나리오 (Mock `:11439`) | `partial` 갱신 | `final` 상태 | 저장 버튼 | `useChat`의 `error.message` |
| :--- | :--- | :--- | :--- | :--- |
| 허용되지 않은 enum (`severity: "CRITICAL"`) | 1회 (`15ms`, 임시 표시) | `null` | 비활성화 | `Validation failed: Invalid option: expected one of "P0"\|"P1"\|"P2"\|"P3"` |
| 잘린 JSON (`done_reason: "length"`) | 0회 | `null` | 비활성화 | `Structured output generation failed: ollama.structuredOutput: the response was cut off because the maximum token limit was reached (done_reason=length); raise modelOptions.options.num_predict` |

눈여겨볼 지점은 enum 불일치 케이스입니다. JSON 문법 자체는 유효했기 때문에 `partial`에 `CRITICAL` 값이 `15ms` 시점에 한 번 반영되었지만, 이어진 서버 Zod 검증에서 차단되어 `final`은 `null`로 남았습니다. 만약 저장 버튼을 `disabled={!partial}`처럼 잘못 연결했다면 검증에 실패한 `CRITICAL` 값이 백엔드 API로 그대로 전송되었을 것입니다.

반면 `done_reason: "length"`로 JSON이 중간에 끊긴 경우에는 `OllamaTextAdapter.structuredOutput()`이 `JSON.parse` 이전에 길이에 의한 절단을 먼저 감지해 예외를 던지므로 `partial`도 0회로 유지되고, `modelOptions.options.num_predict` 상향이 필요하다는 원인 메시지가 그대로 노출됩니다.

## 운영 적용 전 점검 항목

> `partial`은 UI 프리뷰 전용 상태입니다. `final !== null`이 확인되기 전에는 저장·발행·외부 API 호출 버튼을 비활성화하고, 서버 저장 엔드포인트에서도 `BugTriageSchema.safeParse`를 한 번 더 실행해 클라이언트 우회를 막아야 합니다.
{: .prompt-warning }

로컬 모델이나 클라우드 모델에 TanStack AI `outputSchema`를 적용하기 전에 아래 네 가지를 점검하면 예상치 못한 파싱 장애를 줄일 수 있습니다.

- **어댑터별 스트리밍 방식 확인**: `@tanstack/ai-ollama@1.1.1`은 구조화 출력 시 `stream: false`로 일괄 응답합니다. 클라우드 어댑터로 전환하면 `partial`이 여러 번 점진 갱신될 수 있으므로, 렌더링 코드는 1회 일괄 도착과 다회 점진 갱신 양쪽 모두에서 안전하게 동작하도록 작성합니다.
- **토큰 한도(`num_predict`) 여유 확보**: 재현 단계 배열이나 요약 필드가 길어지면 `done_reason=length`로 응답이 끊길 수 있습니다. 스키마에 문자열 배열이 포함될 때는 `modelOptions.options.num_predict`를 기본값보다 넉넉하게 설정하고 오류 시 재시도 UX를 제공합니다.
- **스키마 깊이와 enum 개수 최소화**: 로컬 소형 모델일수록 중첩 객체가 깊거나 enum 후보가 많으면 `format: outputSchema` 제약을 걸어도 의미 없는 값을 채우거나 분류 품질이 떨어집니다. 꼭 필요한 평탄한 필드부터 시작하는 편이 안정적입니다.
- **리버스 프록시 버퍼링 해제**: Next.js Route Handler가 반환하는 SSE 응답이 Nginx 등 프록시에서 묶이지 않도록 `X-Accel-Buffering: no` 헤더를 유지합니다.

## 참고 자료

{% linkpreview "https://tanstack.com/ai/latest/docs/guides/structured-outputs" %}

{% linkpreview "https://tanstack.com/ai/latest/docs/adapters/ollama" %}

{% linkpreview "https://zod.dev/" %}
