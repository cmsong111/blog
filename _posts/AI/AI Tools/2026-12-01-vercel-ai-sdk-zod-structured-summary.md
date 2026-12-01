---
title: "Vercel AI SDK와 Zod로 스트리밍 요약 검증하기"
description: "같은 Jekyll 릴리스 노트로 구조화된 응답을 만들고, 생성 중에 받은 일부 데이터와 Zod 검증을 통과한 최종 데이터를 어떻게 다룰지 확인합니다."
date: 2026-12-01 00:40:00 +0900
tags: [ai, typescript, structured-output, json-schema]
alt_url: /en/posts/vercel-ai-sdk-zod-structured-summary/
---

> Jekyll 4.4.0 릴리스 노트를 구조화된 객체로 요약해 봤습니다. 미리보기에 쓸 부분 출력과 저장에 쓸 최종 객체를 나누고, Zod가 오류를 잡는 시점을 확인했습니다.

> Node.js 22.23.3, Vercel AI SDK `7.0.185`, Zod `4.6.7`에서 확인했습니다. 모델 응답은 SDK의 `MockLanguageModelV4`에 고정된 JSON 조각을 넣어 재현했습니다. 외부 모델 호출 없이 SDK의 스트림 처리와 Zod 검증을 확인한 결과입니다. [AI SDK 테스트 도구](https://ai-sdk.dev/docs/ai-sdk-core/testing)
{: .prompt-info }

## 릴리스 노트 한 건의 출력 계약 정하기

Jekyll 4.4.0에서 Ruby 최소 버전은 2.7로 올라갔습니다. Liquid에서 코드 블록의 강조 줄을 지정할 수 있게 됐고, `csv`, `base64`, `json`이 런타임 의존성에 포함됐습니다. 이 내용을 화면에 보여줄 때는 일반 변경 목록과 호환성 변경 목록을 따로 꺼낼 수 있으면 편합니다. [Jekyll 4.4.0 릴리스](https://github.com/jekyll/jekyll/releases/tag/v4.4.0)

[OpenRouter 응답을 직접 파싱한 실습](/posts/openrouter-json-schema-structured-output/)과 동일하게 세 필드를 사용했습니다. `version`은 문자열, `features`와 `breaking_changes`는 문자열 배열입니다. 세 키가 모두 있어야 하고, 해당 사항이 없으면 빈 배열을 반환하도록 했습니다. 정의에 없는 키까지 거부할 수 있게 `z.strictObject`를 선택했습니다. 이렇게 두면 버전을 숫자로 받거나 호환성 목록에 문자열 하나를 받는 경우도 계약 위반으로 다룰 수 있습니다. [Zod 객체 스키마](https://zod.dev/api?id=zstrictobject)

## SDK가 스키마를 사용하는 두 시점

OpenRouter 실습에서는 요청에 보낼 JSON 스키마를 직접 작성하고, 응답의 메시지 문자열을 파싱해 같은 계약으로 검사했습니다. 여기서는 Zod 스키마를 `Output.object({ schema })`로 전달합니다. 테스트에서는 SDK가 모델 어댑터에 넘긴 옵션에 JSON 응답 형식, 세 필수 키, 추가 키 금지 설정이 들어 있었습니다. 모델이 돌려준 최종 텍스트도 SDK가 파싱하고 같은 Zod 스키마로 검증했습니다. 실제 제공업체에서 요청 계약을 강제하는 범위는 어댑터와 모델의 지원 범위에 따릅니다. [AI SDK Output 레퍼런스](https://ai-sdk.dev/docs/reference/ai-sdk-core/output)

| 필요한 결과 | 호출과 읽을 값 |
| --- | --- |
| 작업이 끝난 뒤 검증된 객체 하나 | `generateText`가 반환한 결과의 `output` |
| 작성 중 화면에 보여줄 미리보기 | `streamText` 결과의 `partialOutputStream` |
| 스트리밍이 끝난 뒤 저장할 객체 | `streamText` 결과의 `output`을 기다린 뒤 얻는 값 |

한 번에 요약 객체를 받는 작업에는 `generateText`가 간단합니다. [요약 텍스트를 실시간으로 표시한 화면](/posts/vercel-ai-sdk-openrouter-streaming/)에 구조화 출력을 적용할 때는 미리보기와 검증을 마친 결과에 서로 다른 상태를 둡니다. [AI SDK 구조화 출력](https://ai-sdk.dev/docs/ai-sdk-core/generating-structured-data) · [streamText 레퍼런스](https://ai-sdk.dev/docs/reference/ai-sdk-core/stream-text)

서버에서 모델을 호출하는 함수에 스키마와 부분 출력 처리를 함께 둡니다. `showPreview`는 현재 요청에서 스냅샷을 전달받는 콜백입니다. 화면에서 바로 볼 수 있게 보내려면 여기서 UI로 보낼 데이터 이벤트를 발행하고, 호출이 완료된 뒤의 반환값을 최종 객체로 받습니다.

```ts
import { Output, streamText, type DeepPartial, type LanguageModel } from 'ai';
import { z } from 'zod';

const schema = z.strictObject({
  version: z.string(),
  features: z.array(z.string()),
  breaking_changes: z.array(z.string()),
});

export async function streamSummary(
  model: LanguageModel,
  prompt: string,
  showPreview: (snapshot: DeepPartial<z.infer<typeof schema>>) => void,
) {
  const result = streamText({ model, prompt, output: Output.object({ schema }) });

  for await (const snapshot of result.partialOutputStream) {
    showPreview(snapshot);
  }

  return await result.output;
}
```

`await result.output`의 거부는 이 함수를 호출하는 쪽에서 처리합니다. 미리보기 값은 도착할 때마다 사용할 수 있는 필드를 확인해 표시합니다.

## 부분 출력에 필드가 생기는 순서 보기

첫 조각에서는 `version`이 `4.`까지만 채워졌습니다. 다음에는 버전이 `4.4.0`이 됐지만 `features`의 첫 문구는 작성 중이었고, `breaking_changes`는 아직 없었습니다. 마지막에는 일반 변경 두 건과 호환성 변경 한 건이 포함된 객체를 받았습니다.

부분 출력은 지금까지 도착한 텍스트에서 읽을 수 있는 값을 조립한 스냅샷입니다. 키가 아직 없을 수 있고, 문자열과 배열 항목은 뒤따르는 조각에 따라 길어질 수 있습니다. 잘못된 타입이 일시적으로 보이기도 했습니다. `features`에 문자열을 넣은 테스트에서는 그 문자열이 부분 출력에 나타났지만 최종 객체는 거부됐습니다. 화면에서는 확인된 배열만 목록으로 렌더링하고, 아직 오지 않은 키는 생성 중으로 표시하는 방식이 맞습니다. 저장이나 복사는 최종 객체를 확보한 뒤 활성화할 수 있습니다. [부분 출력의 타입과 검증 시점](https://ai-sdk.dev/docs/reference/ai-sdk-core/output)

## 검증 실패와 원문 대조하기

테스트에서 `await result.output`이 거부되면 `NoObjectGeneratedError.isInstance`로 오류를 구별할 수 있었습니다. `cause`를 함께 읽으면 스키마 검증 실패와 JSON 파싱 실패의 층위가 드러납니다. 정상 종료로 표시된 테스트에서도 키 누락이나 타입 불일치가 있으면 객체 생성은 실패했습니다. [NoObjectGeneratedError 레퍼런스](https://ai-sdk.dev/docs/reference/ai-sdk-errors/ai-no-object-generated-error)

| 고정 응답에 넣은 값 | SDK의 최종 결과 |
| --- | --- |
| 세 필드와 일치하는 Jekyll 요약 | 객체 반환 |
| 배열이어야 할 `features`에 문자열을 전달 | 타입 검증 실패 |
| `breaking_changes` 키를 생략하거나 `null`을 전달 | 타입 검증 실패 |
| 스키마에 정의하지 않은 키를 추가 | 타입 검증 실패 |
| JSON 중간에서 끊기고 종료 사유가 `length` | JSON 파싱 실패 |
| `breaking_changes`에 빈 배열을 전달 | 스키마 검증 통과 |
| `version`에 문자열 `4.9.0`을 전달 | 스키마 검증 통과 |

빈 배열을 허용한 이유는 호환성 변경이 없는 릴리스에도 같은 타입을 쓰기 위해서입니다. 다만 이번 Jekyll 릴리스에서 빈 배열을 받으면 Ruby 최소 버전이 올라갔다는 사실이 빠진 것입니다. `4.9.0`도 문자열로는 유효해서 스키마를 통과했습니다. 이 값은 테스트에서 입력의 버전 `4.4.0`과 비교해 별도로 걸러냈습니다. 알려진 버전은 원문이나 조회한 릴리스 태그와 대조하고, 변경 목록의 사실과 누락 여부는 원문과 함께 검토해야 합니다.

## 화면에서 최종값을 확정하는 기준

부분 출력이 올 때는 생성 중인 내용을 보여주고, 최종 검증을 통과하면 화면을 확정 상태로 바꿉니다. 최종 결과가 실패하면 생성 중인 문구를 성공 결과로 남겨 두지 않고 오류 상태를 보여줍니다. 저장이 필요한 경우에는 최종 객체와 원문 대조 결과를 확인한 뒤 저장합니다. 이렇게 하면 스트리밍의 빠른 피드백을 유지하면서 저장소가 받는 값에는 일관된 계약을 적용할 수 있습니다.

{% linkpreview "https://ai-sdk.dev/docs/ai-sdk-core/generating-structured-data" %}
