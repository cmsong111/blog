---
title: "LSP Semantic Tokens 상대 인코딩과 3.18 주요 변경점"
description: "LSP Semantic Tokens의 5-정수 상대 인코딩 규칙, full·delta·range 선택 기준, LSP 3.18의 inlineCompletion과 하위 호환성 구조를 공식 스펙과 검산 예제로 정리합니다."
date: 2026-07-30 12:00:00 +0900
tags: [lsp, architecture, parsing, performance, dx]
alt_url: /en/posts/lsp-semantic-tokens-and-3-18-spec/
mermaid: true
---

> LSP의 Semantic Tokens는 문법 트리와 타입 해석 결과를 5개 정수 단위의 상대 배열로 압축해 전송합니다. 이 글은 `SemanticTokensLegend`와 5-정수 델타 디코딩 규칙, `full`·`full/delta`·`range` 선택 기준, 그리고 LSP 3.18의 주요 추가 스펙이 Capability 협상으로 하위 호환성을 유지하는 방식을 정리합니다.

> 이 글은 Microsoft 공식 LSP 3.17 및 3.18 스펙을 기준으로 작성했습니다. 인코딩 검산 수치는 macOS 환경의 Python 3에서 공식 스펙 규칙을 구현해 확인한 결과입니다.
{: .prompt-info }

## 정규식 하이라이팅의 한계와 Semantic Tokens

에디터의 기본 문법 강조는 주로 TextMate 문법 같은 정규식 규칙에 의존합니다. 정규식은 키워드나 문자열 리터럴을 빠르게 색칠할 수 있지만, 파일 전체의 심볼 해석이 필요한 구분은 처리하지 못합니다. 같은 식별자라도 지역 변수인지 함수 파라미터인지, `val`로 선언된 읽기 전용(`readonly`) 변수인지, 표준 라이브러리에 정의된 함수인지 판단하려면 언어 서버의 AST와 타입 정보가 필요합니다.

그렇다고 언어 서버가 토큰마다 `{ "line": 0, "startChar": 4, "length": 5, "type": "variable", "modifiers": ["readonly"] }` 형태의 JSON 객체를 만들어 보내면 통신 비용이 급격히 커집니다. 수천 줄짜리 소스 파일에는 토큰이 수만 개 이상 들어 있고, 사용자가 한 글자를 수정할 때마다 직렬화·전송·역직렬화 비용이 에디터의 렌더링 지연으로 이어집니다.

LSP 3.16에서 도입되어 3.17·3.18까지 이어지는 **Semantic Tokens**는 이 문제를 두 가지 설계로 해결합니다. 첫째, 토큰 타입과 수식어 문자열을 초기화 시점에 한 번만 사전(`SemanticTokensLegend`)으로 교환합니다. 둘째, 실제 토큰 목록은 키 이름 없는 단일 정수 배열(`data: uinteger[]`)에 직전 토큰 기준의 상대 좌표로 압축해 보냅니다.

## SemanticTokensLegend와 5-정수 상대 인코딩 원리

서버는 `initialize` 응답의 `capabilities.semanticTokensProvider.legend`에 자신이 사용할 토큰 종류와 수식어 목록을 선언합니다.

```json
{
  "semanticTokensProvider": {
    "legend": {
      "tokenTypes": ["keyword", "variable", "function"],
      "tokenModifiers": ["readonly", "defaultLibrary"]
    },
    "full": { "delta": true },
    "range": true
  }
}
```

이 사전이 합의되면 본문 응답(`SemanticTokens.data`)에는 문자열이 전혀 들어가지 않습니다.

- **`tokenType`**: `tokenTypes` 배열의 0 기반 인덱스입니다. 위 사전에서는 `keyword`가 `0`, `variable`이 `1`, `function`이 `2`가 됩니다.
- **`tokenModifiers`**: `tokenModifiers` 배열 인덱스를 비트로 매핑한 비트마스크(`1 << index`)입니다. `readonly`는 `0b01`(`1`), `defaultLibrary`는 `0b10`(`2`)이며, 두 수식어가 동시에 붙으면 비트 OR 연산으로 `0b11`(`3`)이 됩니다. 수식어가 없으면 `0`입니다.

`data` 배열은 항상 5의 배수 길이를 가지며, 연속된 5개 정수가 하나의 토큰을 표현합니다.

```text
[deltaLine, deltaStartChar, length, tokenType, tokenModifiers]
```

여기서 구현 실수가 가장 자주 발생하는 지점은 **`deltaLine` 값에 따라 `deltaStartChar`의 기준이 달라진다**는 규칙입니다.

- **`deltaLine == 0` (직전 토큰과 같은 줄)**: `deltaStartChar`는 직전 토큰의 시작 열(`prevStartChar`)로부터 떨어진 상대 거리입니다. 따라서 현재 시작 열은 `prevStartChar + deltaStartChar`가 됩니다.
- **`deltaLine > 0` (새로운 줄로 이동)**: 줄이 바뀌었으므로 `deltaStartChar`는 새 줄의 `0`번 열부터 센 절대 시작 열입니다. 현재 시작 열은 그대로 `deltaStartChar`가 됩니다.

```mermaid
flowchart TD
    A["5개 정수 튜플 읽기"] --> B{"deltaLine == 0?"}
    B -->|"예 (같은 줄)"| C["line = prevLine<br/>col = prevStartChar + deltaStartChar"]
    B -->|"아니오 (새 줄)"| D["line = prevLine + deltaLine<br/>col = deltaStartChar"]
    C --> E["Legend 인덱스 · 비트마스크 복원"]
    D --> E
```

이 규칙을 실제 코드 예제로 검산해 보겠습니다. 다음과 같은 두 줄짜리 Kotlin 코드(0번 줄과 2번 줄, 1번 줄은 빈 줄)가 있고, 앞서 선언한 `legend`를 사용한다고 가정합니다.

```kotlin
// Line 0
val count = 42

// Line 2 (앞에 공백 2칸)
  println(count)
```

네 개 토큰(`val`, `count`, `println`, `count`)을 LSP 스펙에 따라 인코딩하면 `data` 배열은 다음과 같은 20개 정수가 됩니다.

```json
{
  "resultId": "1",
  "data": [0, 0, 3, 0, 0, 0, 4, 5, 1, 1, 2, 2, 7, 2, 2, 0, 8, 5, 1, 1]
}
```

이 배열을 5개씩 끊어 디코딩하면 원본 절대 좌표와 정확히 일치합니다.

| 순서 | 5-정수 튜플 | `deltaLine` 분기 | 복원 좌표 `(line, col, len)` | 토큰·타입·수식어 |
| :--- | :--- | :--- | :--- | :--- |
| 1 | `[0, 0, 3, 0, 0]` | 첫 토큰 (`0 + 0`, `0 + 0`) | `(0, 0, 3)` | `val` · `keyword` · 없음(`0`) |
| 2 | `[0, 4, 5, 1, 1]` | `deltaLine == 0` (`0 + 4 = 4`) | `(0, 4, 5)` | `count` · `variable` · `readonly`(`1`) |
| 3 | `[2, 2, 7, 2, 2]` | `deltaLine > 0` (절대 열 `2`) | `(2, 2, 7)` | `println` · `function` · `defaultLibrary`(`2`) |
| 4 | `[0, 8, 5, 1, 1]` | `deltaLine == 0` (`2 + 8 = 10`) | `(2, 10, 5)` | `count` · `variable` · `readonly`(`1`) |

3번째 토큰 `println`은 0번 줄에서 2번 줄로 넘어왔으므로 `deltaLine = 2`이고, `deltaStartChar = 2`는 직전 토큰의 열(`4`)과 무관하게 2번 줄의 절대 열 `2`를 뜻합니다. 반면 4번째 토큰 `count`는 같은 2번 줄에 있으므로 `deltaLine = 0`이며, 직전 토큰 `println`의 시작 열 `2`에 `deltaStartChar = 8`을 더해 절대 열 `10`을 복원합니다.

이때 `deltaStartChar`와 `length`의 단위는 [LSP 문서 동기화와 UTF-16 위치 인코딩 협상](/posts/lsp-document-sync-utf16-position-encoding/)에서 다룬 `positionEncoding` 협상 결과(기본값 UTF-16 코드 유닛)를 그대로 따릅니다.

아래는 위 규칙을 그대로 구현한 최소 Kotlin 디코더 예시입니다.

```kotlin
// SemanticTokenDecoder.kt (LSP 3.17/3.18 상대 인코딩 디코딩 로직)
data class DecodedToken(
    val line: Int,
    val startChar: Int,
    val length: Int,
    val tokenType: String,
    val modifiers: List<String>,
)

fun decodeSemanticTokens(
    data: IntArray,
    tokenTypes: List<String>,
    tokenModifiers: List<String>,
): List<DecodedToken> {
    require(data.size % 5 == 0) { "Semantic token data length must be a multiple of 5" }
    val result = ArrayList<DecodedToken>(data.size / 5)
    var prevLine = 0
    var prevStartChar = 0

    for (i in data.indices step 5) {
        val deltaLine = data[i]
        val deltaStart = data[i + 1]
        val line = prevLine + deltaLine
        val startChar = if (deltaLine == 0) prevStartChar + deltaStart else deltaStart
        val modifierBits = data[i + 4]
        val modifiers = tokenModifiers.filterIndexed { bit, _ -> (modifierBits and (1 shl bit)) != 0 }

        result += DecodedToken(
            line = line,
            startChar = startChar,
            length = data[i + 2],
            tokenType = tokenTypes[data[i + 3]],
            modifiers = modifiers,
        )
        prevLine = line
        prevStartChar = startChar
    }
    return result
}
```

## `full` · `full/delta` · `range` 요청 방식 비교와 선택 기준

LSP는 문서 크기와 편집 패턴에 맞춰 세 가지 Semantic Tokens 요청 메서드를 제공합니다.

- **`textDocument/semanticTokens/full`**: 문서 전체의 `data` 배열을 한 번에 반환합니다.
- **`textDocument/semanticTokens/full/delta`**: 클라이언트가 직전 응답의 `previousResultId`를 함께 보내면, 서버는 전체 배열 대신 `SemanticTokensDelta`의 `edits`(`start`, `deleteCount`, `data`)로 정수 배열의 바뀐 구간만 패치합니다.
- **`textDocument/semanticTokens/range`**: 현재 화면(viewport)처럼 지정한 `Range` 안의 토큰만 계산해 반환합니다.

| 구분 | `full` | `full/delta` | `range` |
| :--- | :--- | :--- | :--- |
| **전송 페이로드** | 매번 문서 전체 `data` | 변경된 정수 슬라이스(`edits`)만 | 요청한 `Range` 내부 토큰만 |
| **서버 상태 관리** | 무상태(Stateless) 가능 | 문서별 이전 `resultId`·배열 스냅샷 보관 필요 | 무상태(Stateless) 가능 |
| **구현 복잡도** | 낮음 | 높음 (배열 diff 및 캐시 무효화 필요) | 중간 (범위 필터링 및 증분 파싱 필요) |
| **적합한 상황** | 중소형 파일, 초기 서버 구현 | 대형 파일의 잦은 타이핑, 원격·저대역폭 환경 | 수만 줄 파일의 초기 화면 빠른 렌더링 |

**언제 `full/delta`나 Semantic Tokens를 쓰지 말아야 하는가**도 분명합니다. 파일 크기가 수백 줄 수준이거나 서버가 무상태 구조를 유지해야 한다면 `full/delta`는 과도한 복잡도를 부릅니다. 이전 `data` 배열을 메모리에 유지하고 최소 편집 거리를 계산하다가 오프셋이 한 칸만 어긋나도 파일 하단 전체의 색상이 틀어집니다. 또한 Semantic Tokens로 TextMate 문법을 완전히 대체하려 해서는 안 됩니다. 언어 서버가 초기화되거나 타입 검사를 끝내기 전까지는 정규식 문법 강조가 즉각적인 피드백을 제공하고, Semantic Tokens는 그 위에 의미 기반 계층을 덧씌우는 역할로 두는 편이 에디터 응답성 면에서 유리합니다.

## LSP 3.18 주요 추가 스펙과 Capability 하위 호환성

LSP 3.17 이후 작업이 진행된 **LSP 3.18**은 AI 코드 보조, 다중 범위 포매팅, 코드 액션의 스니펫 편집처럼 최신 에디터 워크플로우에서 필요해진 기능을 공식 프로토콜로 흡수했습니다.

| 추가 스펙 (`@since 3.18.0`) | 메시지 / 구조 유형 | 핵심 역할 | 협상 Capability |
| :--- | :--- | :--- | :--- |
| **`textDocument/inlineCompletion`** | Client → Server Request | 드롭다운 자동완성과 분리된 인라인 고스트 텍스트 제안 | `inlineCompletionProvider` / `textDocument.inlineCompletion` |
| **`textDocument/rangesFormatting`** | Client → Server Request | 한 문서 안의 떨어진 여러 `Range`를 한 번의 요청으로 포매팅 | `documentRangeFormattingProvider` (`rangesSupport`) |
| **`SnippetTextEdit`** | `WorkspaceEdit` 확장 타입 | 코드 액션·리팩토링 편집 결과에 탭 스톱·플레이스홀더 스니펫 허용 | `workspace.workspaceEdit.snippetEditSupport` |
| **`workspace/foldingRange/refresh`** | Server → Client Request | 설정·프로젝트 구조 변경 시 클라이언트에 폴딩 범위 재조회 요청 | `workspace.foldingRange.refreshSupport` |

눈여겨볼 점은 LSP가 이런 신규 기능을 추가하면서도 **프로토콜 버전 번호로 구버전 클라이언트와의 연결을 끊지 않는다**는 구조입니다. [LSP 기본 프로토콜과 생명주기, 기능 협상 동작 원리](/posts/lsp-base-protocol-lifecycle-capabilities/)에서 살펴본 것처럼, 모든 기능은 `initialize` 단계의 `ClientCapabilities`와 `ServerCapabilities` 플래그로 개별 협상됩니다.

예를 들어 서버가 3.18 스펙을 구현했더라도, 연결된 클라이언트가 `workspace.workspaceEdit.snippetEditSupport: true`를 보내지 않았다면 `SnippetTextEdit` 대신 일반 `TextEdit`으로 폴백해야 합니다. `workspace/foldingRange/refresh` 역시 클라이언트가 `workspace.foldingRange.refreshSupport: true`를 선언했을 때만 호출할 수 있습니다.

실제 에디터(VS Code, Neovim, Helix 등)와 언어 서버 SDK의 3.18 기능 지원 속도는 기능마다 다릅니다. 따라서 3.18 기능을 도입할 때는 스펙 문서 존재 여부만 보지 말고, 대상 클라이언트가 해당 Capability를 선언하는지 런타임에 반드시 분기해야 하위 호환성이 깨지지 않습니다.

## 구현 및 운영 시 주의사항과 정리

Semantic Tokens와 LSP 3.18 기능을 구현할 때 실무에서 자주 부딪히는 함정은 다음과 같습니다.

> **주의: 토큰 정렬 순서와 다중 줄 토큰 처리**
> `data` 배열은 부호 없는 정수(`uinteger[]`)이므로 토큰은 반드시 `(line, startChar)` 오름차순으로 정렬되어 있어야 합니다. 순서가 뒤바뀌면 `deltaLine`이나 `deltaStartChar`가 음수가 되어 프로토콜 규격을 위반합니다. 또한 클라이언트가 `textDocument.semanticTokens.multilineTokenSupport: true`를 선언하지 않았다면, 여러 줄에 걸친 블록 주석이나 멀티라인 문자열은 줄 단위로 쪼개어 별도 토큰으로 보내야 합니다.
{: .prompt-warning }

> **주의: `full/delta`의 `previousResultId` 미스 처리**
> 서버 재시작이나 캐시 만료로 클라이언트가 보낸 `previousResultId`를 찾지 못해도 에러를 던질 필요는 없습니다. LSP 스펙은 `textDocument/semanticTokens/full/delta` 요청에 대해 `SemanticTokensDelta` 대신 전체 `SemanticTokens` 객체를 그대로 반환하는 폴백을 공식 허용합니다.
{: .prompt-warning }

실무에서 Semantic Tokens와 LSP 3.18 기능을 설계·검증할 때는 아래 항목을 기준으로 점검하는 편이 안전합니다.

- **Legend 고정과 비트폭 확인**: LSP `uinteger` 범위가 `0` ~ `2^31 - 1`(31비트)이므로 `tokenModifiers` 수식어 개수가 31개(0~30번 비트)를 넘지 않도록 설계했는가?
- **`deltaLine == 0` 분기 단위 테스트**: 같은 줄 연속 토큰과 빈 줄을 건너뛴 다음 줄 토큰을 포함한 테스트 케이스로 인코더·디코더 왕복(round-trip) 일치를 검증했는가?
- **인코딩 단위 일치**: `deltaStartChar`와 `length`가 UTF-8 바이트 길이가 아니라 협상된 `positionEncoding`(기본 UTF-16 코드 유닛)으로 계산되는가?
- **단계적 도입**: 처음부터 `full/delta`를 무리하게 구현하기보다 `full`로 정확성을 확보한 뒤, 대형 파일 지연이 측정될 때 `full/delta`나 `range`를 추가하는가?
- **3.18 Capability 가드**: `SnippetTextEdit`, `workspace/foldingRange/refresh`, `inlineCompletion` 등 3.18 기능 호출 전 `ClientCapabilities` 확인과 구버전 폴백 경로를 두었는가?

## 참고 자료

{% linkpreview "https://microsoft.github.io/language-server-protocol/specifications/lsp/3.18/specification/" %}

{% linkpreview "https://microsoft.github.io/language-server-protocol/specifications/lsp/3.17/specification/" %}
