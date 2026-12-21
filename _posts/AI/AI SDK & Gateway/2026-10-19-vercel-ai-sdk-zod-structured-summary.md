---
title: "Vercel AI SDK와 Zod로 구조화 스트림의 저장 조건 검증하기"
description: "고객 문의 분류를 스트리밍하며 미리보기와 최종 객체를 확인합니다. 잘린 JSON, 허용하지 않은 분류, 다른 문의 ID가 저장을 통과하는지 Vercel AI SDK 7과 Zod로 테스트합니다."
date: 2026-10-19 00:40:00 +0900
tags: [ai, structured-output, json-schema, testing]
alt_url: /en/posts/vercel-ai-sdk-zod-structured-summary/
---

> 고객 문의 분류 화면에 `billing`이 보이더라도 저장 전에 최종 출력을 확인해야 합니다. 로컬 테스트에서 닫는 중괄호가 없는 JSON도 분류 미리보기를 만들었지만, 최종 객체 검증에서 거절됐습니다.

## 1. 미리보기에 쓸 값과 저장할 값의 경계

고객 지원 화면에서 문의 내용을 모델에 보내고 `ticketId`와 `category`를 돌려받습니다. 허용된 분류는 `billing` 또는 `technical`입니다. 응답이 생성되는 동안에는 화면 미리보기를 갱신해 대기 체감을 줄이고, 응답이 끝까지 도착해 검증을 통과한 뒤에만 분류 결과를 저장합니다.

이때 화면에 잠깐 표시되는 미리보기 값과 데이터베이스에 저장할 확정 값의 조건은 완전히 다릅니다. 예를 들어 첫 조각에서 `category`가 `bil`까지만 도착할 수 있습니다. 화면에는 생성 중이라는 신호를 줄 수 있지만, 이 불완전한 문자열로 담당 팀을 배정하면 결제 문의가 엉뚱한 업무 흐름으로 빠집니다. 반대로 JSON 문법과 Zod 형식 검사를 모두 통과하더라도 요청한 문의 ID가 `T-42`인데 모델이 형식에 맞는 `T-99`를 반환할 수 있습니다. 이런 도메인 불일치는 스키마 검증 바깥의 애플리케이션 계층에서 한 번 더 걸러야 합니다.

| 처리 구간 | 검사하는 값 | 통과 시 다음 동작 | 실패 시 처리 |
| :--- | :--- | :--- | :--- |
| `partialOutputStream` | 지금까지 도착한 JSON에서 복구 가능한 값 | 생성 중 미리보기 갱신 | 저장 금지, 최종 결과 대기 |
| `await result.output` | 완성된 JSON 구문과 Zod 스키마 | 검증된 객체를 업무 검사에 전달 | `NoObjectGeneratedError` 처리 |
| 애플리케이션 업무 검사 | 응답의 `ticketId`와 원본 ID 일치 여부 | 통과한 분류를 저장(`save`) | `TicketMismatchError` 발생 및 저장 차단 |

### 언제 구조화 스트리밍을 쓰지 말아야 하는가

모든 구조화 출력에 `streamText`와 `partialOutputStream`을 붙일 필요는 없습니다. 백그라운드 배치 분류, 웹훅 후처리, 큐 컨슈머처럼 사람이 화면에서 생성 과정을 지켜볼 필요가 없는 파이프라인에서는 스트리밍 미리보기가 UI 상태 관리 비용만 늘립니다. 이런 경우에는 스트림 대신 완성된 응답만 기다리는 단일 호출(`generateText` + `Output.object`)을 선택하는 편이 오류 복구와 로깅이 훨씬 단순합니다. 반대로 운영자가 대시보드에서 응답 지연을 체감하는 대화형 화면이라면, 미리보기 상태와 저장 확정 상태를 UI에서 명확히 분리할 때만 구조화 스트리밍이 가치를 냅니다.

| 방식 | 체감 지연시간 | UI 상태 복잡도 | 적합한 사용처 |
| :--- | :--- | :--- | :--- |
| `streamText` + `Output.object` | 첫 미리보기 빠름 | 높음 (임시·확정 상태 분리 필수) | 운영 대시보드, 대화형 편집 화면 |
| `generateText` + `Output.object` | 전체 완료까지 대기 | 낮음 (단일 객체 또는 오류) | 배치 파이프라인, 웹훅, 큐 워커 |
| 비구조화 텍스트 + 정규식 파싱 | 토큰 표시 빠름 | 중간 (파싱 깨짐 잦음) | 임시 프로토타입 한정 (DB 저장 비권장) |

아래 로컬 재현 코드에서 `maxRetries: 0`을 명시한 이유는 SDK 내부 재시도 뒤에 실패가 가려지지 않고 각 오류 경계가 즉시 드러나게 하기 위해서입니다. 프로덕션에서는 일시적인 5xx 네트워크 재시도는 허용하되 스키마 오류와 토큰 잘림은 별도 분기로 처리해야 합니다.

---

## 2. 부분 JSON과 최종 JSON의 파싱 경로

`streamText`에 `Output.object({ schema })`를 전달하면 AI SDK가 두 갈래의 파싱 경로를 내부적으로 운용합니다.

- **부분 출력 경로(`partialOutputStream`)**: 누적된 텍스트를 부분 JSON 파서로 해석합니다. 아직 닫히지 않은 문자열이나 중괄호가 있어도 읽을 수 있는 필드만 낙관적으로 복구해 미리보기 객체로 내보냅니다.
- **최종 출력 경로(`result.output`)**: 스트림이 끝난 뒤 완성된 전체 문자열을 엄격한 JSON으로 파싱하고, 그 결과를 Zod 스키마와 대조합니다. 구문이 잘렸거나 열거형·정규식 제약에 어긋나면 `result.output` 프로미스가 `NoObjectGeneratedError`로 거절됩니다. [AI SDK 7.0.187의 파싱 구현](https://github.com/vercel/ai/blob/2052b77ab22e6a6f86389752557e260db939d152/packages/ai/src/generate-text/output.ts)

생성 단계에도 스키마가 쓰입니다. [Gemini의 구조화 출력 예제](/posts/gemini-structured-output-json-schema/)처럼 구조화 생성을 지원하는 프로바이더는 스키마를 토큰 생성 제약으로 직접 활용합니다. 다만 프로바이더가 스키마 제약을 지원하더라도 출력 토큰 한도 도달, 중간 네트워크 단절, 프롬프트와 무관한 ID 치환은 여전히 애플리케이션이 마주치는 실패입니다. 이번 로컬 실험에서는 고정된 청크를 반환하는 모의 모델을 사용해, 특정 프로바이더의 정확도가 아니라 애플리케이션의 검증 경계가 실제로 잘못된 저장을 막는지 확인합니다.

화면에 결과가 준비됐는지 판단할 때는 미리보기 객체에 필드가 모두 채워졌는지 세는 방식 대신 반드시 `await result.output`의 성공을 기다려야 합니다. 닫는 중괄호가 빠진 잘린 응답도 미리보기 단계에서는 필요한 필드를 모두 갖춘 것처럼 보일 수 있으며, 아래 세 번째 테스트가 바로 이 상황을 재현합니다.

---

## 3. 원본 문의 ID까지 확인하고 저장하기

다음은 `structured.mjs` 전체 코드입니다. `triageSchema`는 ID 형식(`^T-\d+$`)과 허용 분류 목록(`billing`, `technical`)을 검사합니다. 어느 문의의 결과를 저장할지는 호출자가 넘긴 `ticket.id`가 결정하며, `save`는 스키마 검증과 원본 ID 비교를 모두 통과한 뒤에만 호출됩니다.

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

저장할 행의 식별자를 서버가 이미 알고 있다면 응답 스키마에서 `ticketId`를 아예 빼고, 저장 함수에 원본 ID를 직접 바인딩하는 편이 더 안전합니다. 모델이 여러 문의를 한 번에 분류해 응답마다 식별자가 꼭 필요한 경우에는 반환된 ID가 모두 요청 배치에 속하는지 확인하고, 중복 ID나 누락 ID를 어떻게 처리할지 도메인 규칙을 함께 정해야 합니다. 이 예제는 문의 한 건에 대한 응답 한 건을 검증하는 최소 경계를 다룹니다.

---

## 4. 저장이 실행됐는지 로컬 테스트로 검증하기

Node.js 22에서 새 디렉터리를 만들고 위 구현을 `structured.mjs`로 저장합니다. 아래 테스트(`structured.test.mjs`)는 닫는 중괄호를 생략한 잘린 JSON 응답에서 `partialOutputStream`이 `billing` 미리보기를 내보내더라도, 최종 객체가 `NoObjectGeneratedError`로 거절되고 `save` 콜백은 호출되지 않는지 확인합니다.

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

2026년 12월 3일에 실행한 전체 로컬 실험에서는 네 가지 시나리오를 확인했습니다. 모델 응답에는 고정한 이벤트를 사용했습니다.

```text
preview={"ticketId":"T-42","category":"bil"} · saved={"ticketId":"T-42","category":"billing"}
preview=shipping · error=AI_NoObjectGeneratedError · saved=0
preview=billing · error=AI_NoObjectGeneratedError · saved=0
schema=valid · returned=T-99 · source=T-42 · saved=0
```

각 테스트 결과가 보여주는 경계는 명확합니다.

1. **정상 분할 스트림**: `billing` 단어가 중간에 나뉘어 도착해 첫 미리보기에는 `bil`이 표시되었지만, 스트림 종료 후 완성된 `billing` 객체만 저장되었습니다.
2. **허용되지 않은 열거형 (`shipping`)**: JSON 구문은 완성됐지만 Zod의 `z.enum(['billing', 'technical'])` 검증에서 거절되어 `NoObjectGeneratedError`가 발생했고 저장은 0건이었습니다.
3. **닫는 중괄호가 없는 잘린 JSON**: 부분 파서가 미리보기에는 `billing`을 표시했지만 최종 JSON 파싱에서 실패했습니다. 앞선 스키마 오류와 마찬가지로 `NoObjectGeneratedError.isInstance(error)`에 해당하며 저장 배열은 비어 있었습니다.
4. **형식은 맞지만 다른 문의 ID (`T-99`)**: 같은 `triageSchema.safeParse`를 통과했지만 원본 `T-42`와 비교하는 업무 검사에서 `TicketMismatchError`가 발생해 저장을 차단했습니다.

---

## 5. 운영 함정과 고객 지원 화면 적용 체크리스트

구조화 스트림을 실제 서비스에 붙일 때는 검증 실패와 토큰 잘림이 사용자 화면과 재시도 로직에 어떤 영향을 주는지 미리 정리해야 합니다.

> `for await (const draft of result.partialOutputStream)` 루프 안에서 데이터베이스 저장, 담당 팀 배정, 외부 웹훅 호출 같은 부수 효과를 절대 실행하지 마세요. 또한 `NoObjectGeneratedError`가 출력 토큰 한도 부족이나 지나치게 엄격한 정규식 때문에 반복 발생하는데도 무조건 재시도(`maxRetries`)만 늘리면, 같은 실패 응답을 반복 생성하며 토큰 비용과 지연시간만 늘어납니다.
{: .prompt-warning }

운영 환경에서 구조화 스트림을 적용하기 전에 아래 항목을 점검합니다.

- [ ] 미리보기 UI에 "생성 중" 상태를 명시하고, 확정 분류 배지와 후속 액션 버튼은 `await result.output`과 업무 검사가 모두 끝난 뒤에만 활성화하는가?
- [ ] `NoObjectGeneratedError`(잘린 JSON·스키마 불일치), 도메인 불일치(`TicketMismatchError`), 저장소 쓰기 오류를 서로 다른 실패 상태로 구분해 로깅하고 사용자에게 안내하는가?
- [ ] 서버가 이미 식별자를 알고 있는 단건 작업에서는 모델 응답에 ID를 되돌려받기보다 원본 ID를 직접 바인딩하고, 배치 응답에서는 ID 소속·중복·누락을 검증하는가?
- [ ] 토큰 한도 도달로 인한 JSON 잘림을 감지했을 때 무작정 동일 파라미터로 재시도하지 않고 `maxOutputTokens` 조정이나 폴백 경로를 분리했는가?
- [ ] 스키마 통과 여부와 별개로, 실제 레이블된 고객 문의 데이터셋으로 `billing`/`technical` 분류 정확도와 오분류 복구 절차를 평가했는가?

{% linkpreview "https://ai-sdk.dev/docs/ai-sdk-core/generating-structured-data" %}

{% linkpreview "https://zod.dev/" %}
