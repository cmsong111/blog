---
title: "TanStack AI와 Ollama로 React SSE 스트리밍과 중단 처리 구현하기"
description: "TanStack AI v1.11.0과 로컬 Ollama(qwen2.5:1.5b)를 Next.js Route Handler와 React useChat에 연결해 SSE 스트리밍, stop() 서버 중단 전파, HTTP 400 및 업스트림 오류 처리를 구현합니다."
date: 2026-10-18 10:00:00 +0900
tags: [ai, react, nextjs, ollama, sse]
alt_url: /en/posts/tanstack-ai-ollama-react-sse-streaming-abort/
mermaid: true
image:
  path: /assets/images/2026-10-18/tanstack-ai-sse-streaming-active.webp
  alt: TanStack AI와 로컬 Ollama qwen2.5:1.5b로 HikariCP 스택 트레이스를 실시간 SSE 스트리밍 분석하는 화면
---

> 사내 서버 스택 트레이스를 외부 API로 보내지 않고 로컬 Ollama로 분석하려면, 브라우저의 `useChat` 스트림과 서버의 `AbortController`, 그리고 HTTP 400·업스트림 오류 경로를 한 세트로 연결해야 합니다. `@tanstack/ai@1.11.0`, `@tanstack/ai-react@1.3.0`, `@tanstack/ai-ollama@1.1.1`, `qwen2.5:1.5b` 조합으로 로컬 에러 로그 분석기를 구성하고 스트리밍·중도 중단·오류 복구 동작을 확인한 결과를 정리합니다.

> 검증 환경: macOS(Apple Silicon), Node.js `22.23.3`, Next.js `15.5.29`(App Router, `runtime = 'nodejs'`), React `19.3.1`, `@tanstack/ai@1.11.0`, `@tanstack/ai-react@1.3.0`, `@tanstack/ai-ollama@1.1.1`, Ollama `0.40.18`(`qwen2.5:1.5b`).
{: .prompt-info }

## 로컬 에러 로그 분석에 SSE와 중단 제어가 필요한 이유

장애 대응 중 수집되는 Spring Boot 스택 트레이스에는 내부 클래스 경로, 테이블 이름, 트랜잭션 맥락이 그대로 담깁니다. 이런 로그를 외부 상용 LLM API로 바로 전송하기 어려운 환경에서는 로컬 Ollama를 두고 내부 분석 도구를 띄우는 편이 안전합니다.

문제는 로컬 모델의 응답이 길어질 때 생깁니다. 일반 `fetch`로 완성된 응답만 기다리면 사용자는 수 초에서 수십 초 동안 빈 화면을 보게 되고, 잘못된 로그를 붙여넣어 중간에 멈추고 싶어도 서버와 Ollama는 끝까지 토큰을 계속 생성합니다. 반대로 SSE(`text/event-stream`)로 스트리밍하면 첫 토큰이 도착하는 즉시 원인 후보를 읽기 시작할 수 있고, 브라우저에서 연결을 끊는 순간 서버 생성 루프도 함께 멈출 수 있습니다.

TanStack AI를 사용할 때도 무조건 스트리밍을 켜는 것이 정답은 아닙니다. 응답 형태와 호출 위치에 따라 방식을 나누는 편이 깔끔합니다.

| 구분 | `useChat` + SSE 스트리밍 (`stream: true`) | 단발성 `fetch` JSON (`stream: false`) |
| :--- | :--- | :--- |
| 적합한 작업 | 로그 분석, 요약, 대화형 어시스턴트처럼 사람이 바로 읽는 긴 텍스트 | 백그라운드 배치 분류, 웹훅 후처리, 고정 크기 단답 생성 |
| 체감 응답 속도 | 첫 `TEXT_MESSAGE_CONTENT` delta 도착 시 즉시 렌더링 | 전체 생성이 끝나야 응답 본문 확인 가능 |
| 중도 취소 비용 | `stop()` → `request.signal` → `AbortController`로 서버 생성 중단 가능 | 타임아웃 외에는 사용자가 중간에 끊기 어려움 |
| 인프라 요구사항 | 리버스 프록시 버퍼링 해제(`X-Accel-Buffering: no`) 필요 | 일반 HTTP JSON API 설정 그대로 사용 |

짧은 분류 작업이나 서버 내부 배치처럼 사람이 생성 과정을 지켜볼 필요가 없다면 `stream: false`가 훨씬 단순합니다. 반대로 대화형 UI에서 수백 토큰 이상의 분석 결과를 보여줄 때는 SSE 스트리밍과 중단 전파를 함께 설계해야 로컬 GPU·CPU 점유가 쌓이지 않습니다.

```mermaid
flowchart TD
    A["React useChat\n(fetchServerSentEvents)"] -->|"POST /api/analyze"| B["Next.js Route Handler\n(chatParamsFromRequest)"]
    B -->|"request.signal -> AbortController"| C["chat() + createOllamaChat\n(qwen2.5:1.5b)"]
    C -->|"TEXT_MESSAGE_CONTENT SSE"| A
    A -.->|"stop() 호출 시 연결 종료"| B
    B -.->|"abortController.abort()"| C
```

## Next.js Route Handler에서 Ollama 스트림과 AbortController 연결하기

서버 측 Route Handler는 세 가지 책임을 맡습니다. 첫째, AG-UI 규격 요청 본문을 `chatParamsFromRequest(request)`로 파싱하고 잘못된 요청을 HTTP `400`으로 돌려보냅니다. 둘째, `request.signal`의 `abort` 이벤트를 새 `AbortController`에 연결해 브라우저가 스트림을 끊을 때 `chat()` 실행까지 중단합니다. 셋째, `toServerSentEventsResponse()`로 `text/event-stream` 응답을 반환합니다.

`@tanstack/ai@1.11.0`에서는 `chat()` 호출 시 `threadId`가 필수 인자입니다. 기존 0.x 예제에서 쓰던 `conversationId`는 제거되었으므로 `chatParamsFromRequest(request)`가 꺼내 주는 `params.threadId`를 그대로 넘겨야 타입 오류 없이 동작합니다.

```ts
// src/app/api/analyze/route.ts
import {
  chat,
  chatParamsFromRequest,
  toServerSentEventsResponse,
} from '@tanstack/ai'
import { createOllamaChat } from '@tanstack/ai-ollama'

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

  const url = new URL(request.url)
  const host = url.searchParams.get('host') || 'http://127.0.0.1:11434'
  const model = url.searchParams.get('model') || 'qwen2.5:1.5b'

  const abortController = new AbortController()
  const onAbort = () => abortController.abort()

  if (request.signal.aborted) {
    onAbort()
  } else {
    request.signal.addEventListener('abort', onAbort, { once: true })
  }

  const stream = chat({
    adapter: createOllamaChat(model, host),
    messages: params.messages,
    threadId: params.threadId,
    systemPrompts: [
      'You are a senior backend reliability engineer analyzing Spring Boot and PostgreSQL stack traces.',
      'Respond in clear, structured English with: 1) Root Cause Candidates, 2) Immediate Diagnostic Commands (SQL / JVM), and 3) HikariCP Mitigation Checklist.',
    ],
    stream: true,
    abortController,
  })

  return toServerSentEventsResponse(stream, {
    abortController,
    headers: {
      'X-Accel-Buffering': 'no',
    },
  })
}
```

> `chatParamsFromRequest(request)`는 깨진 JSON이나 필수 필드 누락 요청을 받으면 일반 `Error`가 아니라 `Response` 인스턴스(HTTP `400`)를 `throw`합니다. Next.js Route Handler에서 `try/catch`로 잡아 `if (err instanceof Response) return err`로 직접 반환하지 않으면 HTTP `500`으로 변환되므로 반드시 분기해야 합니다.
{: .prompt-warning }

위 코드에서 `runtime = 'nodejs'`와 `dynamic = 'force-dynamic'`을 함께 선언한 점도 중요합니다. Node.js 런타임에서는 클라이언트가 연결을 닫을 때 `request.signal`이 `abort` 이벤트를 발화하며, 이를 `chat()`과 `toServerSentEventsResponse()` 양쪽에 넘긴 `abortController`에 연결하면 스트림 루프가 즉시 종료됩니다. 실험에서는 오류 경로 검증을 위해 쿼리 파라미터(`host`, `model`)로 엔드포인트를 바꿀 수 있게 두었지만, 실제 운영 코드에서는 서버 환경 변수로 고정해 SSRF 위험을 차단해야 합니다.

## React useChat으로 스트리밍 텍스트, Stop 버튼, 오류 배너 분리하기

클라이언트에서는 `fetchServerSentEvents('/api/analyze')`로 어댑터를 만들고 `useChat`에 전달합니다. 서버와 마찬가지로 `useChat`에도 `threadId`가 필수입니다. 연결 객체는 `useMemo`로 감싸 렌더링마다 새 인스턴스가 생기지 않게 유지합니다.

`messages`의 각 항목은 단순 문자열이 아니라 `parts` 배열을 가지므로, `type === 'text'`인 파트만 추려 본문을 조립합니다. 또한 사용자가 `stop()`을 눌렀을 때 정상 완료(`Completed`)와 구분되도록 `abortedManually` 상태를 따로 두면, 중단된 부분 응답을 완성된 분석 결과로 오인하지 않습니다.

```tsx
// src/app/log-analyzer/page.tsx (핵심 발췌)
'use client'

import { useMemo, useState } from 'react'
import { fetchServerSentEvents, useChat } from '@tanstack/ai-react'

function extractText(
  parts: ReadonlyArray<{ type: string; content?: string }>,
): string {
  return parts
    .filter((p) => p.type === 'text' && typeof p.content === 'string')
    .map((p) => p.content)
    .join('')
}

export default function LogAnalyzerPage() {
  const [logInput, setLogInput] = useState(SAMPLE_STACK_TRACE)
  const [abortedManually, setAbortedManually] = useState(false)
  const [deltaCount, setDeltaCount] = useState(0)

  const connection = useMemo(
    () => fetchServerSentEvents('/api/analyze'),
    [],
  )

  const { messages, sendMessage, stop, clear, isLoading, error } = useChat({
    threadId: 'log-analyzer-local',
    connection,
    onChunk: (chunk) => {
      if (chunk.type === 'TEXT_MESSAGE_CONTENT') {
        setDeltaCount((c) => c + 1)
      }
    },
  })

  const latestAssistant = [...messages]
    .reverse()
    .find((m) => m.role === 'assistant')
  const assistantText = latestAssistant
    ? extractText(latestAssistant.parts as Array<{ type: string; content?: string }>)
    : ''

  const handleAnalyze = async () => {
    setAbortedManually(false)
    setDeltaCount(0)
    clear()
    await sendMessage(`Analyze this production stack trace:\n\n${logInput}`)
  }

  const handleStop = () => {
    setAbortedManually(true)
    stop()
  }

  return (
    <section>
      <button type="button" onClick={handleAnalyze} disabled={isLoading || !logInput.trim()}>
        Analyze Log
      </button>
      <button type="button" onClick={handleStop} disabled={!isLoading}>
        Stop Generation
      </button>

      {error && (
        <div role="alert">
          <strong>Stream Error:</strong> {error.message}
        </div>
      )}

      {abortedManually && !isLoading && !error && (
        <div>
          <strong>Generation Aborted:</strong> Client called <code>stop()</code>;
          partial response preserved and server <code>request.signal</code> aborted.
        </div>
      )}

      <pre>{assistantText}</pre>
    </section>
  )
}
```

`onChunk` 콜백을 연결하면 수신되는 AG-UI 청크 타입을 실시간으로 관찰할 수 있습니다. 위 코드에서는 `TEXT_MESSAGE_CONTENT` 청크가 도착할 때마다 `deltaCount`를 올려 스트림 진행 여부를 화면 배지로 표시했습니다. `error`가 채워진 경우에는 `abortedManually` 배너 대신 오류 배너만 노출하도록 조건을 분리했습니다.

## 실제 실행에서 확인한 스트리밍, 중도 중단, 오류 응답

실제 로컬 Ollama(`http://127.0.0.1:11434`, `qwen2.5:1.5b`)에 Spring Boot와 HikariCP 커넥션 풀 타임아웃(`HikariPool-1 - Connection is not available, request timed out after 30000ms (total=10, active=10, idle=0, waiting=24)`, PostgreSQL `settlement_ledger` 락 타임아웃 포함) 스택 트레이스를 입력해 세 가지 시나리오를 검증했습니다.

### 1. 정상 SSE 스트리밍

`Analyze Log`를 클릭하자 `/api/analyze`가 HTTP `200`과 `Content-Type: text/event-stream`을 반환했고, 응답 완료 전에 텍스트가 점진적으로 채워졌습니다. 중간 관찰 시점에 `26` delta(`125`자)가 먼저 렌더링되었고, 최종적으로는 총 `655`개의 `TEXT_MESSAGE_CONTENT` delta(`2,757`자)가 누적된 뒤 `Completed` 상태로 전환되었습니다.

![실시간 SSE 스트리밍 중 isLoading true와 deltas 30, 활성화된 Stop Generation 버튼이 표시된 로컬 에러 로그 분석기 화면](/assets/images/2026-10-18/tanstack-ai-sse-streaming-active.webp)
_그림 1. 로컬 Ollama `qwen2.5:1.5b` 호출 중 `Streaming SSE` 배지, `isLoading: true`, `deltas: 30`, 활성화된 `Stop Generation` 버튼이 표시된 화면._

### 2. `stop()` 호출과 서버 `AbortController` 전파

두 번째 요청에서 `27`개의 delta가 도착한 시점에 `Stop Generation` 버튼을 클릭해 `stop()`을 호출했습니다. 브라우저는 즉시 `isLoading: false`와 `status: ready`로 전환되었고, 그때까지 수신된 `117`자의 부분 분석 텍스트는 지워지지 않고 화면에 그대로 남았습니다.

![stop 호출 직후 Aborted by User 배지, isLoading false, deltas 27과 부분 응답 보존 안내 배너가 표시된 화면](/assets/images/2026-10-18/tanstack-ai-sse-aborted-and-error.webp)
_그림 2. `27` delta 수신 시점에 `stop()`을 호출한 직후 화면. 부분 텍스트 `117`자가 유지되고 `Aborted by User` 배너로 정상 완료와 구분됩니다._

같은 시점의 서버 Route Handler 이벤트 기록을 확인하면, `request_started` 이후 `199ms` 만에 `request_signal_aborted`가 기록되며 `abortController.signal.aborted`가 `true`로 바뀐 것을 확인할 수 있습니다.

```json
[
  {
    "timestamp": "2026-12-02T13:59:51.139Z",
    "runId": "run-1796219991137-itkcq7",
    "event": "request_started",
    "abortControllerAborted": false,
    "detail": "host=http://127.0.0.1:11434 model=qwen2.5:1.5b"
  },
  {
    "timestamp": "2026-12-02T13:59:51.338Z",
    "runId": "run-1796219991137-itkcq7",
    "event": "request_signal_aborted",
    "abortControllerAborted": true,
    "detail": "request.signal fired abort"
  }
]
```

### 3. HTTP 400 잘못된 요청 본문과 업스트림 연결 실패

잘못된 요청 본문 처리는 `curl`로 확인했습니다. 깨진 JSON이나 필수 필드가 빠진 JSON을 `/api/analyze`로 보내면 `chatParamsFromRequest(request)`가 던진 `400` `Response`가 그대로 반환됩니다.

```bash
curl -sS -i -X POST http://127.0.0.1:3199/api/analyze \
  -H 'Content-Type: application/json' \
  -d '{"messages": [BROKEN_JSON'
```

```text
HTTP/1.1 400 Bad Request
...
Invalid AG-UI request body. See docs/migration/ag-ui-compliance.md.
```

업스트림 Ollama 장애 시나리오는 응답하지 않는 로컬 포트(`http://127.0.0.1:19999`)로 전환해 검증했습니다. 요청 직후 `useChat`의 `error` 객체에 `fetch failed`가 채워지고 `isLoading: false`, `status: error`로 종료되면서 화면 상단에 오류 배너가 표시됩니다.

![연결 불가능한 포트 19999 요청 시 Error 배지, isLoading false, deltas 0과 Stream Error fetch failed 배너가 표시된 화면](/assets/images/2026-10-18/tanstack-ai-sse-upstream-error.webp)
_그림 3. 응답하지 않는 Ollama 포트(`:19999`)로 요청했을 때 `Error` 배지, `isLoading: false`, `Stream Error: fetch failed` 배너가 표시된 화면._

| 검증 시나리오 | 입력 조건 | 관찰 결과 |
| :--- | :--- | :--- |
| 정상 SSE 스트리밍 | 로컬 Ollama `qwen2.5:1.5b` (`:11434`), HikariCP 스택 트레이스 | HTTP `200` `text/event-stream`, 중간 `26` delta(`125`자) → 최종 `655` delta(`2,757`자), `Completed` |
| `stop()` 중도 중단 | 스트리밍 중 `27` delta 시점에 `Stop Generation` 클릭 | `isLoading: false`, `117`자 보존, `199ms` 내 서버 `request_signal_aborted`(`abortControllerAborted: true`) |
| 잘못된 요청 본문 | 깨진 JSON / 필수 필드 누락 `POST /api/analyze` | HTTP `400`, `Invalid AG-UI request body...` 반환 |
| 업스트림 연결 실패 | 미사용 포트(`127.0.0.1:19999`) 지정 후 요청 | `useChat` `error`에 `fetch failed`, `isLoading: false`, `status: error` |

## 운영 적용 시 점검 항목

로컬 개발 서버에서는 잘 보이던 SSE 스트리밍과 중단 처리도 실제 배포 환경에서는 몇 가지 설정을 놓치면 깨지기 쉽습니다.

- **리버스 프록시 버퍼링 해제**: Nginx나 인그레스 컨트롤러가 응답을 버퍼링하면 스트림이 끝나야 한꺼번에 도착합니다. Route Handler 응답 헤더에 `X-Accel-Buffering: no`를 포함하고, 프록시 설정에서도 `proxy_buffering off`와 충분한 `proxy_read_timeout`을 맞춰야 합니다.
- **서버 엔드포인트와 모델 고정**: 예제에서는 실패 재현을 위해 쿼리 파라미터로 `host`를 바꿨지만, 운영 Route Handler에서는 Ollama 주소와 허용 모델을 서버 환경 변수나 화이트리스트로 고정해야 합니다.
- **`threadId` 범위와 접근 제어**: `useChat`과 `chat()`에 넘기는 `threadId`는 사용자 세션이나 워크스페이스 단위로 격리하고, 서버에서 요청자가 해당 스레드에 접근할 권한이 있는지 검증해야 합니다.
- **로컬 Ollama 동시성 제한**: 단일 호스트의 Ollama는 동시 추론 요청이 몰리면 대기열이 급격히 길어집니다. Route Handler 앞단에서 사용자별 동시 스트림 수를 제한하고, `stop()` 시 `AbortController`가 확실히 연결되어 불필요한 추론 슬롯을 빨리 비우도록 유지해야 합니다.

> 이 글의 중단 전파 검증은 Next.js Node.js 런타임(`runtime = 'nodejs'`) 단일 로컬 프로세스 기준으로 확인했습니다. 서버리스나 Edge 런타임, 또는 중간에 별도 프록시 계층이 있는 환경에서는 클라이언트 연결 종료 시 `request.signal` 전파 여부를 배포 환경에서 한 번 더 점검하는 편이 안전합니다.
{: .prompt-tip }

## 참고 자료

{% linkpreview "https://tanstack.com/ai/latest/docs/getting-started/quick-start" %}

{% linkpreview "https://tanstack.com/ai/latest/docs/adapters/ollama" %}

{% linkpreview "https://tanstack.com/ai/latest/docs/transports/overview" %}
