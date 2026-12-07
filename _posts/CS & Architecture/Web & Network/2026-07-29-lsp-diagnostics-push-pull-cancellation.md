---
title: "LSP Push·Pull 진단 모델과 요청 취소, ContentModified 처리 구조"
description: "LSP 3.17+ Pull 진단 모델과 기존 Push 모델의 구조적 차이, previousResultId 캐싱, $/cancelRequest·ContentModified(-32801) 및 WorkDoneProgress 처리 원리를 정리합니다."
date: 2026-07-29 12:00:00 +0900
tags: [lsp, architecture, async, concurrency, performance]
alt_url: /en/posts/lsp-diagnostics-push-pull-cancellation/
mermaid: true
---

> 에디터에서 코드를 빠르게 타이핑하는 동안 언어 서버는 이전 버전의 문서를 분석하고, 클라이언트는 이미 낡아 버린 결과를 기다리게 됩니다. 이 글에서는 LSP 3.17/3.18 공식 스펙을 기준으로 Push·Pull 진단 모델의 차이와 선택 기준, `$/cancelRequest` 및 `-32801 ContentModified`를 통한 비동기 상태 정합성 유지 구조, 그리고 `WorkDoneProgress` 진행률 보고 방식을 정리합니다.

> 이 글은 LSP 3.17 및 3.18 공식 스펙을 기준으로 프로토콜 메시지 구조와 상태 전이 규칙을 설명합니다.
{: .prompt-info }

## 빠른 타이핑과 대형 프로젝트에서 진단이 꼬이는 이유

에디터에서 글자를 입력할 때마다 클라이언트는 `textDocument/didChange` 알림으로 변경 내용을 서버에 전달합니다. [문서 동기화와 UTF-16 위치 인코딩 글](/posts/lsp-document-sync-utf16-position-encoding/)에서 다루듯 문서는 편집마다 단조 증가하는 `version` 번호를 갖지만, 서버의 타입 체크나 린트 분석은 키 입력 속도보다 훨씬 느리게 끝나는 경우가 많습니다.

이 속도 차이에서 두 가지 구조적 문제가 발생합니다.

1. **불필요한 계산과 진단 덮어쓰기**: 서버가 변경 알림을 받을 때마다 일방적으로 진단을 밀어 넣는 Push 방식에서는, 사용자가 보지 않는 백그라운드 탭이나 중간 입력 상태까지 계속 분석해 결과를 전송하게 됩니다. 닫힌 파일의 진단을 언제 지울지도 서버가 직접 추적해야 합니다.
2. **오래된 요청(stale request)의 경합**: 문서 버전 10을 기준으로 자동완성이나 진단 요청을 계산하는 도중에 버전 11, 12의 `didChange`가 도착하면, 뒤늦게 완료된 버전 10의 응답이 최신 편집 상태와 어긋납니다. 이때 서버가 일반 에러를 반환하면 에디터 UI에 불필요한 오류 팝업이 뜨고, 반대로 응답을 아예 생략하면 클라이언트의 대기 요청이 누수됩니다.

LSP 스펙은 이 두 문제를 각각 **Pull 진단 모델(LSP 3.17+)**과 **요청 취소(`$/cancelRequest`)·상태 무효화(`-32801 ContentModified`)** 규약으로 풀어냅니다.

## Push 진단과 Pull 진단의 동작 원리

### Push 모델: `textDocument/publishDiagnostics`

초기 LSP부터 사용된 Push 모델은 서버가 분석을 마친 뒤 클라이언트에 **Notification**을 보내는 단방향 구조입니다.

```json
{
  "jsonrpc": "2.0",
  "method": "textDocument/publishDiagnostics",
  "params": {
    "uri": "file:///workspace/src/Main.kt",
    "version": 12,
    "diagnostics": [
      {
        "range": {
          "start": { "line": 4, "character": 8 },
          "end": { "line": 4, "character": 15 }
        },
        "severity": 1,
        "source": "kotlin-lsp",
        "message": "Unresolved reference: compute"
      }
    ]
  }
}
```

Push 알림은 해당 `uri`의 기존 진단 목록을 통째로 교체합니다. 오류가 모두 해결되었거나 파일이 닫혀 진단을 비워야 할 때도 서버가 `diagnostics: []` 빈 배열을 명시적으로 보내야 합니다. LSP 3.15부터 추가된 선택 필드 `version`을 함께 실어 보내면 클라이언트가 이미 더 최신 버전으로 편집된 문서의 낡은 진단을 걸러낼 수 있지만, 알림 자체에는 클라이언트가 요청을 취소하거나 캐시 일치를 협상할 수단이 없습니다.

### Pull 모델: `textDocument/diagnostic`과 `previousResultId`

LSP 3.17에서 도입된 Pull 모델은 제어권을 클라이언트로 옮깁니다. 서버가 `InitializeResult`의 `capabilities.diagnosticProvider`를 선언하면, 클라이언트는 에디터가 실제로 진단을 표시해야 하는 시점(파일 열기, 포커스 전환, 편집 후 디바운스 완료 등)에 `textDocument/diagnostic` **Request**를 보냅니다.

Pull 모델의 핵심은 `resultId` 기반의 조건부 캐싱입니다. 서버는 첫 응답에 `kind: "full"`과 함께 결과 식별자 `resultId`를 내려주고, 클라이언트는 다음 요청에 그 값을 `previousResultId`로 실어 보냅니다.

```mermaid
sequenceDiagram
    participant C as Client
    participant S as Server

    C->>S: textDocument/diagnostic (uri)
    S-->>C: kind: "full", resultId: "v1", items: [...]
    Note over C,S: 주석 수정 등 진단 영향 없는 편집
    C->>S: textDocument/diagnostic (previousResultId: "v1")
    S-->>C: kind: "unchanged", resultId: "v1"
    Note over S: 외부 설정 파일 변경 감지
    S->>C: workspace/diagnostic/refresh (request)
    C->>S: textDocument/diagnostic (previousResultId: "v1")
    S-->>C: kind: "full", resultId: "v2", items: [...]
```

서버가 재분석 결과 이전 진단과 동일하다고 판단하면 전체 `Diagnostic` 배열을 다시 직렬화하지 않고 아래와 같이 `unchanged` 응답만 돌려줍니다.

```json
{
  "jsonrpc": "2.0",
  "id": 18,
  "result": {
    "kind": "unchanged",
    "resultId": "v1"
  }
}
```

### 파일 간 의존성과 워크스페이스 진단

한 파일의 타입 시그니처를 고치면 다른 파일의 에러가 생기거나 사라질 수 있습니다. Pull 모델은 이를 세 가지 장치로 다룹니다.

- **`interFileDependencies`**: 서버가 `diagnosticProvider` 옵션에서 이 값을 `true`로 선언하면, 클라이언트는 한 파일이 바뀔 때 다른 열린 파일의 진단도 다시 당겨와야 함을 인지합니다.
- **`relatedDocuments`**: `textDocument/diagnostic` 응답에 `relatedDocuments` 맵을 포함하면, 단일 파일 요청에 응답하면서 연관된 다른 파일의 `full` 또는 `unchanged` 진단 보고서를 함께 내려줄 수 있습니다.
- **`workspace/diagnostic`과 `workspace/diagnostic/refresh`**: 열려 있지 않은 파일까지 포함해 프로젝트 전체 진단을 수집해야 할 때 클라이언트는 `workspace/diagnostic`을 호출합니다. 이때 파일별 `previousResultIds` 배열을 넘겨 변경되지 않은 파일은 `unchanged`로 건너뛰고, 대량 결과는 `PartialResultParams`로 스트리밍 수신합니다. 반대로 빌드 설정이나 의존성 파일이 바뀌어 클라이언트가 모르는 외부 상태가 변하면, 서버가 `workspace/diagnostic/refresh` 요청을 보내 클라이언트가 진단을 다시 요청하도록 유도합니다.

## Push와 Pull 진단 비교와 선택 기준

두 모델은 단순히 메시지 방향만 다른 것이 아니라, 스케줄링 책임과 캐싱 경계를 어디에 둘지에 대한 아키텍처 선택입니다.

| 비교 항목 | Push (`textDocument/publishDiagnostics`) | Pull (`textDocument/diagnostic` · `workspace/diagnostic`) |
| :--- | :--- | :--- |
| **메시지 유형 및 주도권** | Server → Client Notification (서버 주도) | Client → Server Request/Response (클라이언트 주도) |
| **지원 스펙 버전** | LSP 3.0+ (사실상 모든 클라이언트 지원) | LSP 3.17+ (`diagnosticProvider` 협상 필요) |
| **중복 전송 억제** | 별도 규약 없음 (매번 전체 목록 전송) | `previousResultId`와 `kind: "unchanged"`로 재전송 생략 |
| **요청 취소·재시도** | 알림이므로 개별 취소 불가 | 표준 `$/cancelRequest` 및 `-32802` `retriggerRequest` 지원 |
| **열리지 않은 파일 진단** | 서버가 임의로 푸시 후 수동 정리 필요 | `workspace/diagnostic`으로 클라이언트와 수명 주기 동기화 |
| **구현 복잡도** | 낮음 (분석 완료 시 바로 알림 전송) | 중간 (`resultId` 관리, 파일 간 의존성 및 `refresh` 설계 필요) |

### Pull 진단을 도입하지 말아야 하는 경우

Pull 모델이 스펙상 더 정교하지만, 모든 언어 서버가 무조건 Pull로 전환할 필요는 없습니다.

- **구형·경량 에디터 호환성이 우선일 때**: 클라이언트가 `ClientCapabilities.textDocument.diagnostic`을 광고하지 않으면 Pull 요청 자체가 오지 않습니다. 다양한 에디터 플러그인을 폭넓게 지원해야 한다면 Push를 기본으로 유지하거나, 클라이언트 capability에 따라 분기하는 편이 안전합니다.
- **단일 파일 파싱이 수 밀리초 안에 끝나는 소규모 DSL일 때**: 외부 파일 의존성이 없고 AST 검사 비용이 매우 작다면 `resultId` 캐시와 `refresh` 흐름을 관리하는 복잡도 대비 얻는 이점이 적습니다.
- **외부 빌드 데몬이 비동기 이벤트를 밀어주는 구조일 때**: 컴파일러 워처나 외부 린터 데몬이 자체 스케줄로 파일별 에러를 스트리밍하는 구조에서는 서버가 이를 받아 바로 `publishDiagnostics`로 중계하는 쪽이 자연스럽습니다.

## 요청 취소(`$/cancelRequest`)와 상태 무효화(`-32801 ContentModified`)

진단뿐 아니라 `textDocument/completion`, `textDocument/hover`, `textDocument/semanticTokens/full` 같은 모든 비동기 요청은 편집 경합에 노출됩니다. LSP는 이를 **클라이언트 주도 취소**와 **서버 주도 무효화** 두 축으로 제어합니다.

```mermaid
sequenceDiagram
    participant C as Client
    participant S as Server

    C->>S: Request id=42 (textDocument/completion, v10)
    C->>S: textDocument/didChange (v11)
    C->>S: $/cancelRequest (id=42)
    S-->>C: Error id=42 (code: -32800 RequestCancelled)
    Note over C: UI 에러 미노출, 최신 v11 기준 재요청
    C->>S: Request id=43 (textDocument/completion, v11)
    S-->>C: Result id=43 (v11 자동완성 목록)
```

### `$/cancelRequest`와 `-32800 RequestCancelled`

클라이언트가 더 이상 필요 없는 요청을 중단하고 싶을 때는 `$/cancelRequest` 알림에 해당 요청의 `id`를 담아 보냅니다.

```json
{
  "jsonrpc": "2.0",
  "method": "$/cancelRequest",
  "params": { "id": 42 }
}
```

여기서 자주 놓치는 스펙 규칙이 하나 있습니다. **취소 알림을 받은 서버라도 해당 `id`에 대한 응답(Response)은 반드시 반환해야 합니다.** 계산이 이미 끝났다면 정상 `result`를 그대로 돌려주면 되고(최선 노력 기반), 계산을 중단했다면 에러 코드 `-32800 (RequestCancelled)`를 반환합니다. 응답을 생략하고 조용히 드롭하면 클라이언트의 요청 ID 테이블에 미결 Promise가 계속 쌓이게 됩니다.

### `-32801 ContentModified`와 `-32802 ServerCancelled`

반대로 클라이언트가 아직 `$/cancelRequest`를 보내지 않았더라도, 서버가 먼저 상태 불일치를 감지할 수 있습니다. 예를 들어 워커 스레드가 버전 10 스냅샷을 읽으려는 순간 메인 루프에 버전 11의 `didChange`가 도착한 상황입니다.

이때 서버는 낡은 결과를 억지로 계산하지 않고 **`-32801 (ContentModified)`** 에러를 반환합니다.

```json
{
  "jsonrpc": "2.0",
  "id": 43,
  "error": {
    "code": -32801,
    "message": "Document version 10 was superseded by version 11"
  }
}
```

LSP 스펙은 클라이언트가 `-32801` 응답을 받았을 때 **일반적으로 사용자에게 오류 알림을 노출하지 않도록 권고합니다.** 대신 해당 결과가 여전히 필요하다면 클라이언트가 최신 문서 상태를 기준으로 조용히 요청을 다시 보냅니다.

LSP 3.17에서 추가된 **`-32802 (ServerCancelled)`**는 서버 취소를 명시적으로 지원하는 요청에 한해 서버가 자체 판단으로 작업을 중단할 때 사용합니다. 특히 Pull 진단(`textDocument/diagnostic`, `workspace/diagnostic`)에서는 에러 객체의 `data` 필드에 `{"retriggerRequest": true}`를 실어 재요청 여부를 전달할 수 있으며, `data`를 생략하면 기본값으로 `retriggerRequest: true`가 적용됩니다.

| 에러 코드 | 상수명 | 주된 발생 주체 | 클라이언트 권장 동작 |
| :--- | :--- | :--- | :--- |
| `-32800` | `RequestCancelled` | 클라이언트의 `$/cancelRequest` 수신 후 서버 응답 | UI 에러 미노출, 해당 요청 폐기 |
| `-32801` | `ContentModified` | 분석 중 문서 상태 변경을 감지한 서버 | UI 에러 미노출, 필요 시 최신 상태로 재요청 |
| `-32802` | `ServerCancelled` | 부하·상태 전환 등으로 작업을 중단한 서버(3.17+) | UI 에러 미노출, `retriggerRequest: true`면 재요청 |

## 장기 작업 진행률 보고와 WorkDoneProgress(`$/progress`)

초기 워크스페이스 인덱싱이나 대규모 `workspace/diagnostic`처럼 몇 초 이상 걸리는 작업은 진행 상황을 알려 주지 않으면 사용자가 서버가 멈춘 것으로 오해하기 쉽습니다. LSP는 `$/progress` 알림과 `WorkDoneProgress` 규약으로 상태바 진행률을 표준화합니다.

진행률 토큰(`ProgressToken`, 문자열 또는 정수)을 만드는 경로는 두 가지입니다.

1. **클라이언트 주도 토큰**: 클라이언트가 `initialize`나 `workspace/diagnostic` 같은 요청의 `params.workDoneToken`에 토큰을 담아 보냅니다. 서버는 별도 등록 절차 없이 즉시 해당 토큰으로 `$/progress` 알림을 보낼 수 있습니다.
2. **서버 주도 토큰**: 클라이언트가 `ClientCapabilities.window.workDoneProgress: true`를 선언한 경우, 백그라운드 인덱싱처럼 특정 요청에 묶이지 않은 작업은 서버가 먼저 클라이언트에 `window/workDoneProgress/create` 요청을 보내 토큰 생성을 요청합니다. 클라이언트가 응답한 뒤 서버가 `$/progress` 알림을 전송합니다.

`$/progress`의 `value` 페이로드는 반드시 **`begin` → `report`(0회 이상) → `end`** 순서로 흐릅니다.

```json
{
  "jsonrpc": "2.0",
  "method": "$/progress",
  "params": {
    "token": "workspace-index-1",
    "value": {
      "kind": "begin",
      "title": "Indexing workspace",
      "cancellable": true,
      "message": "0 / 420 files",
      "percentage": 0
    }
  }
}
```

`begin` 단계에서 `cancellable: true`를 설정하면 에디터 상태바에 취소 버튼이 노출됩니다. 사용자가 취소 버튼을 누를 때 전달되는 메시지는 토큰 생성 주체에 따라 다릅니다. **서버 주도 진행률**(`window/workDoneProgress/create`)은 클라이언트가 `window/workDoneProgress/cancel` 알림을 보내고, **클라이언트 주도 진행률**(`workDoneToken`)은 해당 요청 자체에 대한 `$/cancelRequest` 알림으로 취소가 전달됩니다. 어느 경로로 취소되든 서버는 작업을 중단한 뒤 **`kind: "end"` 알림을 보내 진행률 표시를 닫아야 합니다.**

참고로 `$/cancelRequest`와 `$/progress`처럼 `$/` 접두사가 붙은 메서드는 LSP 프로토콜 계층의 확장/제어 메시지를 뜻합니다. 스펙상 서버나 클라이언트가 알지 못하는 `$/` **알림**은 무시할 수 있지만, 알지 못하는 `$/` **요청**은 일반 요청과 동일하게 `-32601 (MethodNotFound)` 응답을 반환해야 합니다.

## 운영 함정과 설계 체크리스트

비동기 진단과 취소 흐름을 실제 언어 서버에 구현할 때는 해피 패스보다 경합 조건에서 문제가 자주 드러납니다.

> **주의: 취소·예외 시 응답 누락과 진행률 고아(orphan) 상태**
> `$/cancelRequest`를 받은 뒤 요청 응답을 보내지 않거나, `WorkDoneProgress` 작업이 예외로 중단되었을 때 `kind: "end"` 알림을 빠뜨리면 에디터 상태바의 로딩 스피너가 영구히 남고 클라이언트 요청 테이블이 계속 커집니다. 요청 핸들러와 진행률 토큰은 반드시 `try/finally` 또는 RAII 가드로 종료 응답·`end` 알림을 보장해야 합니다.
{: .prompt-warning }

설계와 구현을 점검할 때는 아래 다섯 가지 항목을 기준으로 확인하는 편이 안전합니다.

- [ ] **Push/Pull 이중 지원 여부 결정**: 대상 클라이언트의 `textDocument.diagnostic` capability를 확인해 Pull 전용으로 갈지, 미지원 클라이언트용 Push 폴백을 둘지 명확히 분리합니다.
- [ ] **문서 스냅샷 버전 고정**: 비동기 워커가 작업을 시작할 때 문서 `version`과 불변 스냅샷을 캡처하고, 완료 직전 최신 버전과 다르면 `-32801 ContentModified`를 반환하도록 구성합니다.
- [ ] **취소 시 필수 응답 보장**: `$/cancelRequest`로 작업을 중단해도 해당 요청 `id`에 `-32800 RequestCancelled`(또는 이미 완료된 정상 결과)를 반드시 1회 응답합니다.
- [ ] **`resultId` 무효화 범위 점검**: Pull 진단에서 `interFileDependencies: true`인 경우, import 대상 파일이나 설정 파일이 바뀌었을 때 `resultId`가 이전 값으로 재사용되지 않도록 의존성 해시를 포함합니다.
- [ ] **진행률 `end` 알림 보장**: `window/workDoneProgress/create`로 연 토큰은 정상 종료·취소·내부 오류 어느 경로로 빠져나가든 `kind: "end"`를 전송해 정리합니다.

## 참고 자료

{% linkpreview "https://microsoft.github.io/language-server-protocol/specifications/lsp/3.18/specification/" %}
