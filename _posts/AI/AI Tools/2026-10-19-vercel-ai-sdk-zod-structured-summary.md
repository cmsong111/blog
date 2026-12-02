---
title: "Vercel AI SDK와 Zod로 구조화 스트림의 저장 조건 검증하기"
description: "고객 문의 분류를 스트리밍하며 미리보기와 최종 객체를 확인합니다. 잘린 JSON, 허용하지 않은 분류, 다른 문의 ID가 저장을 통과하는지 Vercel AI SDK 7과 Zod로 테스트합니다."
date: 2026-10-19 00:40:00 +0900
tags: [ai, structured-output, json-schema, testing]
alt_url: /en/posts/vercel-ai-sdk-zod-structured-summary/
---

> 고객 문의 분류 화면에 `billing`이 보이더라도 저장 전에 최종 출력을 확인해야 합니다. 로컬 테스트에서 닫는 중괄호가 없는 JSON도 분류 미리보기를 만들었지만, 최종 객체 검증에서 거절됐습니다.

## 미리보기에 쓸 값과 저장할 값

고객 지원 화면에서 문의 내용을 모델에 보내고 `ticketId`와 `category`를 돌려받습니다. 분류는 `billing` 또는 `technical`입니다. 응답이 생성되는 동안에는 미리보기를 갱신하고, 끝까지 도착하면 분류 결과를 저장합니다.

이때 화면에 처음 표시된 분류와 저장할 분류의 조건이 다릅니다. 예를 들어 첫 조각에서 `category`가 `bil`까지 도착할 수 있습니다. 화면은 생성 중임을 보여줄 수 있지만, 이 문자열로 담당 팀을 지정하면 결제 문의가 엉뚱한 업무 흐름으로 들어갑니다. 요청의 문의 ID가 `T-42`인데 모델이 형식에 맞는 `T-99`를 반환하는 경우도 저장 전에 걸러야 합니다.

| 처리 구간 | 검사하는 값 | 다음 동작 |
| --- | --- | --- |
| `partialOutputStream` | 지금까지 도착한 JSON에서 읽을 수 있는 값 | 미리보기 갱신 |
| `await result.output` | 완성된 JSON과 Zod 스키마 | 성공한 객체를 업무 검사에 전달 |
| 업무 검사 | 응답의 문의 ID와 원본 ID의 일치 여부 | 통과한 분류를 저장 |

## 부분 JSON과 최종 JSON의 파싱 경로

`streamText`에 `Output.object({ schema })`를 전달하면 AI SDK가 객체 출력을 처리합니다. 내부에서 부분 출력 경로는 누적 텍스트를 부분 JSON으로 파싱합니다. 아직 닫히지 않은 문자열이나 객체가 있어도 읽을 수 있는 값으로 미리보기를 만들 수 있습니다. 최종 출력 경로는 완성된 문자열을 JSON으로 파싱한 뒤 값을 스키마와 대조합니다. 구문이나 스키마가 맞지 않으면 `result.output`이 거절됩니다. [AI SDK 7.0.187의 파싱 구현](https://github.com/vercel/ai/blob/2052b77ab22e6a6f86389752557e260db939d152/packages/ai/src/generate-text/output.ts)

생성 단계에도 스키마가 쓰입니다. [Gemini의 구조화 출력 예제](/posts/gemini-structured-output-json-schema/)처럼 지원하는 모델은 스키마를 생성 조건으로 사용할 수 있습니다. 이번 모의 모델은 실패를 재현하기 위해 지정한 문자열을 그대로 보내므로, 모델의 정확도 대신 애플리케이션이 받은 결과를 어떻게 다루는지 확인할 수 있습니다.

화면에 결과가 준비됐는지 판단할 때는 미리보기의 모든 필드가 채워졌는지 세기보다 최종 객체의 성공을 기다립니다. 잘린 응답은 필요한 필드를 모두 갖춘 것처럼 보일 수 있습니다. 이번 실습의 세 번째 테스트가 이 상태를 재현합니다.

## 원본 문의 ID까지 확인하고 저장하기

다음은 `structured.mjs`입니다. `triageSchema`는 ID 형식과 분류 목록을 검사합니다. 어느 문의의 결과를 처리하는지는 호출자가 제공한 `ticket.id`가 정합니다. `save`는 두 검사를 통과한 뒤 호출됩니다.

```javascript
import { Output, streamText } from 'ai'
import { z } from 'zod'

export const triageSchema = z.object({
  ticketId: z.string().regex(/^T-\d+$/),
  category: z.enum(['billing', 'technical']),
})

export class TicketMismatchError extends Error {
  constructor() {
    super('The returned ticket ID differs from the source.')
    this.name = 'TicketMismatchError'
  }
}

export async function triageTicket({ model, ticket, onPreview, save }) {
  const result = streamText({
    model,
    prompt: `Classify support ticket ${ticket.id}: ${ticket.text}`,
    output: Output.object({ schema: triageSchema }),
    maxRetries: 0,
  })

  for await (const draft of result.partialOutputStream) {
    onPreview(draft)
  }

  const final = await result.output
  if (final.ticketId !== ticket.id) {
    throw new TicketMismatchError()
  }

  await save(final)
  return final
}
```

저장할 행의 식별자를 서버가 이미 알고 있다면 응답 스키마에서 `ticketId`를 빼고, 저장 함수에 원본 ID를 직접 전달할 수 있습니다. 모델이 여러 입력을 한 번에 처리해 결과에 ID가 필요한 경우에는 입력 목록에 속하는지 확인하고, 중복 결과를 어떻게 처리할지도 정합니다. 이 예제는 문의 한 건에 대한 응답 한 건을 검사합니다.

## 저장이 실행됐는지 테스트하기

Node.js 22에서 새 디렉터리를 만들고 위 구현을 `structured.mjs`로 저장합니다. 아래 테스트는 닫는 중괄호를 생략한 응답에서 미리보기를 읽되 저장을 건너뛰는지 확인합니다. 코드는 `structured.test.mjs`로 저장합니다.

```javascript
import assert from 'node:assert/strict'
import { test } from 'node:test'
import { NoObjectGeneratedError, simulateReadableStream } from 'ai'
import { MockLanguageModelV4 } from 'ai/test'
import { triageTicket } from './structured.mjs'

test('truncated JSON can yield a preview but cannot be saved', async () => {
  const chunks = [
    { type: 'text-start', id: 'text-1' },
    { type: 'text-delta', id: 'text-1', delta: '{"ticketId":"T-42","category":"billing"' },
    { type: 'text-end', id: 'text-1' },
    {
      type: 'finish',
      finishReason: { unified: 'stop', raw: 'stop' },
      usage: { inputTokens: {}, outputTokens: {} },
    },
  ]
  const model = new MockLanguageModelV4({
    doStream: async () => ({ stream: simulateReadableStream({ chunks }) }),
  })
  const previews = []
  const records = []
  await assert.rejects(triageTicket({
    model,
    ticket: { id: 'T-42', text: 'My invoice was charged twice.' },
    onPreview: draft => previews.push(draft),
    save: final => records.push(final),
  }), error => NoObjectGeneratedError.isInstance(error))

  assert.equal(previews[0].category, 'billing')
  assert.deepEqual(records, [])
})
```

```bash
npm init -y
npm install --save-exact ai@7.0.187 zod@4.6.7
node --test structured.test.mjs
```

2026년 12월 3일에 실행한 전체 로컬 실험에서는 아래 조건도 확인했습니다. 모델 응답에는 고정한 이벤트를 사용했습니다.

```text
preview={"ticketId":"T-42","category":"bil"} · saved={"ticketId":"T-42","category":"billing"}
preview=shipping · error=AI_NoObjectGeneratedError · saved=0
preview=billing · error=AI_NoObjectGeneratedError · saved=0
schema=valid · returned=T-99 · source=T-42 · saved=0
```

정상 응답은 `bil`을 먼저 표시하고 `billing`을 저장했습니다. `shipping` 응답은 JSON 구문이 완성됐지만 Zod 열거형에 맞지 않았습니다. 마지막 중괄호가 없는 응답은 미리보기에 `billing`을 표시했고 최종 JSON 파싱에서 실패했습니다. JSON 구문과 스키마에서 발생한 두 실패는 모두 `NoObjectGeneratedError.isInstance(error)`에 해당했고 저장 배열은 비어 있었습니다.

`T-99`는 같은 Zod 스키마의 `safeParse`를 통과했습니다. 원본과 비교하는 구문에서 `TicketMismatchError`가 발생했고 저장은 실행되지 않았습니다. 테스트는 세 실패에서 각각 저장 함수 호출 여부까지 확인합니다.

## 고객 지원 화면에 붙이기

- 미리보기에는 생성 중이라는 표시를 둡니다. 저장된 분류를 표시하는 태그와 권한 있는 작업 버튼은 최종 검사가 끝난 뒤 갱신합니다.
- 최종 객체 거절, 원본 문의 불일치, 저장 오류를 구분할 수 있도록 호출하는 쪽에서 실패 상태를 관리합니다. 마지막 미리보기를 남긴다면 확정된 결과와 구분해 표시합니다.
- 유효한 `billing` 값도 실제 문의에 맞는 분류인지 확인해야 합니다. 자동으로 담당 팀을 바꾸는 서비스라면 분류 정확도와 오분류 처리 기준을 별도로 검증합니다. 이 실습의 네 테스트는 고정 응답이 저장 조건을 통과하는지만 검사합니다.

{% linkpreview "https://ai-sdk.dev/docs/ai-sdk-core/generating-structured-data" %}
