---
title: "LSP 문서 동기화와 UTF-16 위치 인코딩 협상 이해하기"
description: "LSP 3.17·3.18 스펙 기준으로 didOpen·didChange·didSave·didClose 문서 동기화, Full과 Incremental 페이로드 차이, UTF-16 기본 좌표계와 positionEncoding 협상 원리를 정리합니다."
date: 2026-07-28 12:00:00 +0900
tags: [lsp, architecture, parsing, json, troubleshooting]
alt_url: /en/posts/lsp-document-sync-utf16-position-encoding/
mermaid: true
---

> 에디터에서 한글이나 이모지가 포함된 코드를 편집할 때 밑줄이 엉뚱한 위치에 찍히거나, 파일이 커질수록 자동완성 반응이 느려지는 문제는 대부분 LSP 문서 동기화 방식과 UTF-16 위치 인코딩 불일치에서 비롯됩니다. 이 글에서는 LSP 3.17·3.18 공식 스펙을 기준으로 열린 버퍼의 소유권 전환, `Full`과 `Incremental` 동기화의 페이로드 차이, 그리고 `positionEncoding` 협상 규칙을 정리합니다.

> 본 문서는 Microsoft LSP 3.17 / 3.18 공식 스펙을 기준으로 작성되었습니다. 페이로드 크기와 오프셋 수치는 macOS Python 3 환경에서 직접 검산한 결과입니다.
{: .prompt-info }

## 왜 문서 동기화와 위치 인코딩이 함께 어긋나는가

언어 서버는 사용자가 파일을 저장하기 전에도 실시간으로 문법 오류를 표시하고 자동완성을 계산해야 합니다. 디스크에 저장된 파일만 읽어서는 편집 중인 버퍼 상태를 알 수 없으므로, 클라이언트는 편집 이벤트를 JSON-RPC 알림으로 서버에 계속 전달합니다.

문제는 변경 범위를 지정할 때 사용하는 좌표계입니다. LSP의 `Incremental` 동기화는 바뀐 구간의 시작·끝 위치를 `(line, character)`로 전달합니다. 서버가 이 `character` 값을 바이트 오프셋으로 해석하고 클라이언트가 UTF-16 코드 유닛으로 계산했다면, 멀티바이트 문자가 등장하는 순간부터 서버가 들고 있는 인메모리 문서 자체가 깨집니다. 진단 밑줄이 몇 칸씩 밀리는 수준을 넘어, 이후의 모든 `Incremental` 패치가 잘못된 위치에 적용되어 파서가 완전히 무너집니다.

따라서 문서 동기화 프로토콜과 위치 인코딩 규칙은 따로 떼어낼 수 없는 한 쌍으로 이해해야 합니다.

## 문서 동기화 생명주기와 소유권 전환

LSP 스펙에서 열린 텍스트 문서의 생명주기는 네 가지 알림(`Notification`)으로 구성됩니다. 응답을 기다리지 않는 단방향 메시지이기 때문에 클라이언트는 타이핑 흐름을 막지 않고 변경 사항을 보낼 수 있습니다.

```mermaid
sequenceDiagram
    participant C as Client
    participant S as Server
    C->>S: textDocument/didOpen (version: 1)
    Note over C,S: 진실 원천: 클라이언트 버퍼
    C->>S: textDocument/didChange (version: 2)
    C->>S: textDocument/didChange (version: 5)
    C->>S: textDocument/didSave
    C->>S: textDocument/didClose
    Note over C,S: 진실 원천: 디스크 파일
```

핵심은 **문서 진실 원천(Source of Truth)의 소유권 전환**입니다.

1. **`textDocument/didOpen`**: 사용자가 에디터에서 파일을 여는 순간 클라이언트가 문서 URI, 언어 ID, 초기 `version`, 전체 `text`를 서버에 전달합니다. 이 시점부터 `didClose`가 올 때까지 서버는 디스크가 아니라 **클라이언트가 보낸 인메모리 버퍼**를 유일한 진실 원천으로 취급해야 합니다.
2. **`textDocument/didChange`**: 사용자가 문서를 수정할 때마다 클라이언트가 `version`을 높여 변경 내역을 보냅니다. 스펙상 `version`은 **단조 증가(strictly increasing)**해야 하지만 반드시 1씩 연속 증가할 필요는 없습니다. 실행 취소(Undo)나 여러 편집이 묶일 때 버전이 `2`에서 `5`로 건너뛸 수 있습니다.
3. **`textDocument/didSave`**: 사용자가 파일을 디스크에 저장했을 때 전달됩니다. 서버가 저장 시점의 전체 텍스트를 다시 받고 싶다면 초기화 단계의 `TextDocumentSyncOptions.save.includeText`를 `true`로 선언할 수 있습니다. 저장 직전 포맷팅 같은 개입이 필요하면 선택적으로 `willSave`나 `willSaveWaitUntil` 요청을 사용합니다.
4. **`textDocument/didClose`**: 에디터에서 탭을 닫으면 소유권이 다시 파일 시스템으로 돌아갑니다. 서버는 해당 문서의 인메모리 버퍼를 해제하고, 이후 분석이 필요하면 디스크에서 파일을 읽습니다.

초기화 단계의 기능 협상 전체 흐름은 [LSP 기본 프로토콜과 생명주기, 기능 협상 동작 원리](/posts/lsp-base-protocol-lifecycle-capabilities/)에서, `didChange`로 문서 버전이 바뀔 때 진행 중이던 요청을 취소하는 구조는 [LSP Push·Pull 진단 모델과 요청 취소, ContentModified 처리 구조](/posts/lsp-diagnostics-push-pull-cancellation/)에서 다룹니다.

## Full과 Incremental 동기화 비교와 선택 기준

서버는 `initialize` 응답의 `capabilities.textDocumentSync`에서 자신이 지원하는 동기화 방식을 선언합니다. `TextDocumentSyncKind`는 세 가지 값을 가집니다.

- **`None (0)`**: 문서 동기화를 받지 않습니다.
- **`Full (1)`**: `didChange`마다 문서 전체 텍스트를 다시 받습니다.
- **`Incremental (2)`**: 변경된 구간(`range`)과 대체 문자열(`text`)만 받습니다.

두 방식의 차이는 파일이 커질수록 페이로드 크기에서 즉각 드러납니다. 101줄짜리 Kotlin 파일(`fun helper0..99`와 마지막 줄 `val result = helper0(1)`) 끝에 숫자 `0` 한 글자를 삽입했을 때, 실제 JSON-RPC 본문 크기를 측정하면 다음과 같습니다.

```mermaid
xychart-beta
    title "101줄 Kotlin 파일 1글자 삽입 시 didChange 본문 크기 (bytes)"
    x-axis ["Full (1)", "Incremental (2)"]
    y-axis "Payload (bytes)" 0 --> 4000
    bar [3759, 236]
```

동일한 1글자 입력이지만 `Full (1)`은 **3,759바이트**, `Incremental (2)`는 **236바이트**로 약 **15.9배** 차이가 납니다. 수천 줄짜리 소스 파일에서 키를 한 번 누를 때마다 `Full` 방식으로 전체 본문을 직렬화·전송·파싱하면 stdio 파이프 대역폭과 GC 비용이 선형으로 불어납니다.

`Incremental (2)` 메시지는 `contentChanges` 배열 안에 `range`와 `text`를 담아 전달합니다.

```json
{
  "jsonrpc": "2.0",
  "method": "textDocument/didChange",
  "params": {
    "textDocument": {
      "uri": "file:///workspace/Main.kt",
      "version": 2
    },
    "contentChanges": [
      {
        "range": {
          "start": { "line": 100, "character": 23 },
          "end": { "line": 100, "character": 23 }
        },
        "text": "0"
      }
    ]
  }
}
```

이때 `contentChanges` 배열의 각 항목은 **배열 순서대로 순차 적용**해야 합니다. 두 번째 변경 항목의 `range`는 원래 문서가 아니라 첫 번째 변경이 이미 반영된 직후의 문서 상태를 기준으로 계산되기 때문입니다.

| 비교 항목 | `None (0)` | `Full (1)` | `Incremental (2)` |
| :--- | :--- | :--- | :--- |
| 전송 데이터 | 없음 | 변경마다 전체 문서 텍스트 | 변경된 `range`와 대체 `text` |
| 101줄 1글자 삽입 페이로드 | 0 bytes | 3,759 bytes | 236 bytes |
| 서버 구현 복잡도 | 매우 낮음 | 낮음 (문자열 교체) | 높음 (라인 인덱스·로프·인코딩 변환 필요) |
| 증분 파서(Tree-sitter 등) 연계 | 불가 | 비효율적 (전체 재파싱) | 유리 (변경 범위만 재파싱) |
| 적합한 상황 | 디스크 전용 린터 | 설정 파일·DSL·초기 프로토타입 | 범용 언어 서버·대용량 소스 편집 |

### 언제 `Incremental`을 쓰지 말아야 하는가

무조건 `Incremental (2)`가 정답은 아닙니다. 서버 내부 파서가 증분 파싱을 지원하지 않고 매번 파일 전체를 처음부터 다시 파싱하며, 다루는 문서가 수십~수백 줄 규모의 설정 파일이나 소형 DSL이라면 `Full (1)`이 훨씬 안전합니다. `Incremental`을 도입하면 라인 테이블(또는 Rope 자료구조) 유지, 배열 순차 적용, 그리고 바로 뒤에 설명할 위치 인코딩 변환까지 모두 정확히 구현해야 합니다. 이 중 하나만 어긋나도 클라이언트와 서버의 문서 내용이 영구적으로 갈라지는 동기화 드리프트(sync drift)가 발생합니다.

## LSP 기본 좌표계가 UTF-16인 이유와 오프셋 불일치

LSP에서 문서 내 특정 지점은 0부터 시작하는 `Position(line, character)`으로 표현하며, `Range`는 `start` 포함, `end` 미포함(`[start, end)`) 반열린 구간입니다. 여기서 가장 많은 버그를 부르는 규칙은 **`Position.character`의 기본 단위가 UTF-16 코드 유닛**이라는 점입니다.

LSP는 Microsoft가 VS Code와 TypeScript 언어 서버를 분리하면서 만든 프로토콜입니다. JavaScript·TypeScript 런타임과 Electron 기반 VS Code, 그리고 Java·C# 문자열 모델이 모두 UTF-16 코드 유닛 인덱싱을 기본으로 삼았기 때문에 프로토콜 기본값도 UTF-16으로 굳어졌습니다.

반면 Rust, Go, 최신 C++ 프로젝트나 UTF-8 바이트 슬라이스를 다루는 파서는 문자열을 UTF-8 바이트 오프셋으로 색인합니다. ASCII 문자만 있을 때는 세 인코딩의 오프셋이 모두 같아 문제가 드러나지 않습니다. 하지만 한글이나 이모지가 한 줄에 섞이면 각 문자의 단위 비용이 달라집니다.

| 문자 예시 | 유니코드 범위 | UTF-8 (바이트) | UTF-16 (코드 유닛) | UTF-32 (코드 포인트) |
| :--- | :--- | :--- | :--- | :--- |
| `'a'` (ASCII) | U+0061 | 1 byte | 1 unit | 1 code point |
| `'안'` (한글, BMP) | U+C548 | 3 bytes | 1 unit | 1 code point |
| `'🚀'` (이모지, 비-BMP) | U+1F680 | 4 bytes | 2 units (서로게이트 페어) | 1 code point |

실제 코드 한 줄에서 `foo`의 시작 오프셋이 얼마나 벌어지는지 확인해 보겠습니다. 대상 줄은 `val msg = "안녕🚀"; foo()`이고, `foo` 직전 접두사는 `val msg = "안녕🚀"; `입니다.

```python
# position_offset_check.py (Python 3)
line = 'val msg = "안녕🚀"; foo()'
prefix = line[:line.index('foo')]

utf8_offset = len(prefix.encode('utf-8'))
utf16_offset = len(prefix.encode('utf-16-le')) // 2
utf32_offset = len(prefix)

print(f"prefix       : {prefix!r}")
print(f"UTF-8 bytes  : {utf8_offset}")   # 24
print(f"UTF-16 units : {utf16_offset}")  # 18
print(f"UTF-32 points: {utf32_offset}")  # 17
```

검산 결과는 다음과 같이 갈립니다.

- **UTF-8 바이트 오프셋**: `24` (한글 2자 6B + 이모지 1자 4B + 나머지 ASCII 14B)
- **UTF-16 코드 유닛 오프셋 (LSP 기본값)**: `18` (한글 2자 2유닛 + 이모지 서로게이트 페어 2유닛 + 나머지 ASCII 14유닛)
- **UTF-32 코드 포인트 오프셋**: `17` (문자 개수 그대로 17개)

UTF-8 기반으로 동작하는 언어 서버가 변환 없이 `character: 24`를 응답하고 UTF-16 클라이언트가 이를 그대로 적용하면, 에디터는 실제 `foo`의 시작 위치(`18`)보다 6유닛 뒤인 줄 끝 `()` 바깥을 가리킵니다. 반대로 클라이언트가 보낸 `Incremental` 변경 범위 `character: 18`을 서버가 UTF-8 바이트 `18`로 해석하면, `🚀`(바이트 `17..20`)의 중간인 18번째 바이트를 잘라내어 문자열이 손상되거나 런타임 패닉이 발생합니다.

## LSP 3.17+ `positionEncoding` 협상과 폴백 규칙

UTF-8 기반 언어 서버(예: `rust-analyzer`, `clangd` 등)의 변환 비용과 오프셋 버그를 줄이기 위해 LSP 3.17부터 `positionEncoding` 협상 기능이 공식 추가되었습니다.

협상은 `initialize` 요청과 응답에서 이루어집니다.

1. 클라이언트가 `InitializeParams.capabilities.general.positionEncodings` 배열에 자신이 지원하는 인코딩 목록을 선호 순서대로 담아 보냅니다.
2. 서버는 이 목록 중 하나를 골라 `InitializeResult.capabilities.positionEncoding`에 문자열로 응답합니다.
3. 협상된 인코딩은 해당 세션의 모든 `Position`, `Range`, 문서 동기화, 진단, 시맨틱 토큰 좌표에 일괄 적용됩니다.

클라이언트가 `initialize` 요청에서 지원하는 인코딩 목록을 선언하는 예시입니다.

```json
{
  "capabilities": {
    "general": {
      "positionEncodings": ["utf-8", "utf-16"]
    }
  }
}
```

서버는 이 가운데 사용할 인코딩 하나를 골라 `initialize` 응답의 `capabilities`에 반환합니다.

```json
{
  "capabilities": {
    "positionEncoding": "utf-8",
    "textDocumentSync": 2
  }
}
```

스펙에서 정의한 `PositionEncodingKind` 표준 값은 `"utf-8"`, `"utf-16"`, `"utf-32"` 세 가지입니다. 여기서 반드시 지켜야 할 **폴백 규칙**이 있습니다.

- 클라이언트가 `positionEncodings` 필드를 생략했거나, 서버가 응답에 `positionEncoding`을 명시하지 않으면 양쪽 모두 **`"utf-16"`으로 폴백**해야 합니다.
- 모든 LSP 클라이언트는 하위 호환성을 위해 `"utf-16"`을 필수 지원해야 합니다. 따라서 서버가 `"utf-8"`만 고집하면 `"utf-16"`만 지원하는 클라이언트(구버전 에디터나 기본 VS Code 확장 설정)와 연결했을 때 정상 동작하지 않습니다.

결국 범용 언어 서버라면 `positionEncoding: "utf-8"` 협상을 우선 시도하되, 클라이언트가 `"utf-8"`을 제안하지 않았을 때 `"utf-16"` ↔ 내부 오프셋 변환 테이블로 자연스럽게 폴백하는 구조가 가장 안전합니다.

## 운영 함정 및 정리

문서 동기화와 위치 인코딩을 구현하거나 디버깅할 때 프로덕션에서 자주 마주치는 함정은 다음 네 가지입니다.

> **주의: 문서 동기화·좌표 처리 시 자주 발생하는 4가지 함정**
> 1. **열린 문서를 디스크에서 읽기**: `didOpen` 이후 `didClose` 전까지는 디스크가 오래된 상태입니다. 저장되지 않은 편집 내용을 무시하고 파일을 직접 읽으면 진단과 자동완성이 어긋납니다.
> 2. **`Incremental` 모드에서 `range` 없는 전체 교체 누락**: 서버가 `Incremental (2)`를 선언했더라도 클라이언트는 특정 상황에서 `range`를 생략한 전체 텍스트 교체 항목을 `contentChanges`에 보낼 수 있습니다. `range`가 없으면 문서 전체를 교체하도록 분기해야 합니다.
> 3. **연속 `+1` 버전 가정**: `didChange`의 `version`이 항상 `prev + 1`이라고 단정해 검증을 실패시키면 Undo·리팩토링 배치 편집에서 동기화가 끊어집니다. 단조 증가(`newVersion > oldVersion`)만 확인해야 합니다.
> 4. **줄 끝을 넘는 `character` 값과 서로게이트 페어 경계**: LSP 스펙상 `character` 값이 해당 줄 길이를 넘으면 그 줄의 끝으로 클램핑(clamping)해야 합니다. 또한 UTF-16 오프셋을 UTF-8로 바꿀 때 서로게이트 페어 중간을 가리키는 입력이 들어와도 크래시하지 않도록 경계를 방어해야 합니다.
{: .prompt-warning }

실무에서 LSP 서버·클라이언트를 설계하거나 오프셋 버그를 점검할 때는 아래 체크리스트를 기준으로 확인하면 됩니다.

- [ ] `didOpen`~`didClose` 구간에서 서버가 디스크 대신 인메모리 버퍼를 진실 원천으로 사용하는가?
- [ ] 문서 크기와 파서 구조(증분 파싱 지원 여부)를 기준으로 `Full (1)`과 `Incremental (2)`을 선택했는가?
- [ ] `Incremental` 처리 시 `contentChanges` 배열을 순차 적용하고, `range` 생략 시 전체 교체로 폴백하는가?
- [ ] 한글(`안녕`)과 비-BMP 이모지(`🚀`)가 섞인 테스트 줄로 UTF-8/UTF-16/UTF-32 오프셋 변환을 단위 테스트했는가?
- [ ] `initialize` 시 `general.positionEncodings`를 확인하고, 미협상 시 `"utf-16"` 기본값으로 폴백하는가?

### 참고 자료

{% linkpreview "https://microsoft.github.io/language-server-protocol/specifications/lsp/3.18/specification/" %}

{% linkpreview "https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/" %}
