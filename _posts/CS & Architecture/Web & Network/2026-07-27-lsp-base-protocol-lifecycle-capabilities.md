---
title: "LSP 기본 프로토콜과 생명주기, 기능 협상 동작 원리"
description: "LSP 3.17·3.18 스펙 기준으로 Base Protocol의 Content-Length 바이트 프레이밍, JSON-RPC 2.0 메시지, 생명주기 상태 전이와 종료 코드, 정적·동적 Capability 협상 원리를 정리합니다."
date: 2026-07-27 12:00:00 +0900
tags: [lsp, architecture, networking, json, dx]
alt_url: /en/posts/lsp-base-protocol-lifecycle-capabilities/
mermaid: true
---

> 에디터와 언어 서버가 표준 입출력(`stdio`)으로 통신할 때 `Content-Length`를 문자 수로 계산하거나 `stdout`에 디버그 로그를 남기면 메시지 프레이밍이 즉시 깨집니다. 이 글은 LSP 3.17·3.18 공식 스펙을 기준으로 Base Protocol 프레이밍, 생명주기 상태 전이, 정적·동적 기능 협상의 동작 원리를 정리합니다.

> 본 문서는 **Language Server Protocol 3.17 / 3.18 공식 스펙**을 기준으로 작성했으며, 바이트 길이 비교 수치는 macOS Python 3 환경에서 UTF-8 인코딩으로 직접 검산한 결과입니다.
{: .prompt-info }

## 에디터와 언어 서버를 분리한 이유와 통신 구조

과거에는 에디터(M개)마다 프로그래밍 언어(N개)의 자동 완성, 정의 이동, 진단 기능을 각각 플러그인으로 구현해야 했습니다. 조합 수가 M × N으로 늘어나면서 에디터와 언어 생태계 모두 유지보수 비용이 급격히 커졌습니다. LSP(Language Server Protocol)는 언어 분석 로직을 별도 프로세스인 **언어 서버(Language Server)**로 분리하고, 에디터(**클라이언트**)와 표준 프로토콜로 통신하게 만들어 구현 복잡도를 M + N으로 줄입니다.

LSP 스펙 자체는 특정 전송 계층(Transport)을 강제하지 않습니다. 다만 실무에서는 클라이언트와 서버가 실행되는 환경에 따라 다음 세 가지 전송 방식을 주로 선택합니다.

| 전송 방식 | 동작 방식 | 적합한 환경 | 주의할 점 |
| :--- | :--- | :--- | :--- |
| **`stdio`** | 클라이언트가 서버를 자식 프로세스로 실행하고 `stdin`/`stdout` 파이프로 통신 | 로컬 IDE·CLI 에디터(VS Code, Neovim, Helix)의 기본 방식 | 서버의 일반 `stdout` 출력이 프로토콜 스트림을 즉시 오염시킴 |
| **TCP 소켓** | 지정 포트로 TCP 연결을 맺어 양방향 스트림 통신 | 컨테이너·원격 서버에 띄운 언어 서버, 디버깅용 서버 재사용 | 로컬 바인딩(`127.0.0.1`) 제한과 포트 충돌 관리 필요 |
| **IPC (Named Pipe / Unix Socket)** | OS 네이티브 파이프·도메인 소켓으로 로컬 프로세스 간 통신 | Node.js 기반 확장(VS Code `vscode-languageclient`) | 플랫폼별 경로 규칙 차이 처리 필요 |

어떤 전송 계층을 쓰든 양쪽은 바이트 스트림 위에서 동일한 **Base Protocol** 프레이밍과 **JSON-RPC 2.0** 페이로드를 주고받습니다.

## Base Protocol 프레이밍과 JSON-RPC 2.0 메시지 구조

TCP 소켓이나 `stdio` 파이프는 메시지 경계가 없는 연속된 바이트 스트림입니다. LSP Base Protocol은 HTTP/1.1과 유사한 헤더 영역과 본문 영역을 `\r\n\r\n`(CRLF 두 번)으로 구분해 하나의 메시지를 프레이밍합니다.

```http
Content-Length: 122\r\n
\r\n
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"processId":null,"rootUri":"file:///workspace","capabilities":{}}}
```

헤더 필드 중 **`Content-Length`는 필수**이며, 선택 필드인 `Content-Type`을 생략하면 기본값으로 `application/vscode-jsonrpc; charset=utf-8`이 적용됩니다. 여기서 가장 자주 발생하는 실수는 `Content-Length`에 문자열 길이(코드 포인트 수)를 넣는 것입니다. LSP 스펙은 이 값을 **UTF-8로 인코딩된 본문의 바이트 길이**로 명시합니다.

macOS Python 3 환경에서 두 JSON-RPC 페이로드의 문자 수와 UTF-8 바이트 길이를 직접 검산해 보면 차이가 분명하게 드러납니다.

| 메시지 유형 | JSON-RPC 본문 | 문자 수(`len`) | UTF-8 바이트 길이 | 차이 |
| :--- | :--- | :---: | :---: | :---: |
| ASCII 전용 | `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"processId":null,"rootUri":"file:///workspace","capabilities":{}}}` | `122` | `122` | `0` |
| 한글 + 이모지 | `{"jsonrpc":"2.0","method":"window/logMessage","params":{"type":3,"message":"초기화 완료 🚀"}}` | `87` | **`100`** | **`13`바이트** |

영문과 숫자만 오갈 때는 문자 수와 바이트 길이가 `122`로 같아 버그가 드러나지 않습니다. 하지만 한글(UTF-8 3바이트)과 이모지 `🚀`(UTF-8 4바이트)가 섞인 알림 메시지에 문자 수 `87`을 그대로 넣으면, 수신 측 파서는 앞 `87`바이트를 읽다가 `'완'` 문자의 중간에서 잘라 버리고(닫히지 않은 깨진 JSON), 남은 `13`바이트(`'완'`의 뒷바이트와 `료 🚀"}}`)를 다음 메시지의 헤더로 해석합니다. 그 결과 `Content-Length` 헤더를 찾지 못해 파서가 즉시 실패하거나 다음 `\r\n\r\n`을 기다리며 무기한 대기(hang) 상태에 빠집니다.

본문 페이로드는 **JSON-RPC 2.0** 규격을 따르며, 역할에 따라 세 가지 메시지 타입으로 나뉩니다.

| 메시지 타입 | 필수 주요 필드 | 응답 여부 | 대표 LSP 메서드 예시 |
| :--- | :--- | :---: | :--- |
| **Request** | `jsonrpc`, `id`, `method` (`params` 선택) | 반드시 `Response` 반환 | `initialize`, `textDocument/hover`, `shutdown` |
| **Response** | `jsonrpc`, `id`, `result` 또는 `error` | 없음 | 요청에 대한 결과 또는 오류 객체 |
| **Notification** | `jsonrpc`, `method` (`params` 선택, `id` 없음) | 응답 금지 | `initialized`, `textDocument/didChange`, `exit` |

`Request`와 `Notification`을 가르는 기준은 `id` 필드 유무입니다. 서버가 `Notification`에 대해 실수로 `Response`를 보내거나, 반대로 `Request`의 `id` 타입(정수 또는 문자열)을 바꿔 응답하면 클라이언트의 대기 테이블과 매칭되지 않아 타임아웃이 발생합니다. 참고로 메시지 프레이밍은 항상 UTF-8 바이트 단위를 쓰지만, 문서 내부 커서 위치(`Position.character`)는 별도의 인코딩 협상을 따릅니다. 이 좌표계 차이는 [LSP 문서 동기화와 UTF-16 위치 인코딩 협상](/posts/lsp-document-sync-utf16-position-encoding/)에서 따로 다룹니다.

## 생명주기 상태 전이와 종료 코드 규칙

LSP 세션은 임의의 시점에 언어 기능 요청을 주고받을 수 없고, 스펙이 정한 **초기화 → 정상 동작 → 종료** 상태 전이를 엄격하게 따릅니다.

```mermaid
sequenceDiagram
    participant C as Client (Editor)
    participant S as Language Server

    C->>S: Request: initialize (ClientCapabilities)
    S-->>C: Response: InitializeResult (ServerCapabilities)
    C->>S: Notification: initialized
    Note over C,S: 정상 세션 (문서 동기화·진단·동적 등록)
    C->>S: Request: shutdown
    S-->>C: Response: result = null
    C->>S: Notification: exit
    Note over S: exit code 0 (shutdown 선행 시)
```

생명주기의 각 단계에는 프로토콜 위반을 막기 위한 명확한 에러 코드와 제약이 붙습니다.

1. **`initialize` 이전 요청 거부 (`-32002`)**: 서버가 `initialize` 요청을 받아 응답하기 전에 클라이언트가 `textDocument/hover` 같은 다른 Request를 보내면, 서버는 반드시 에러 코드 **`-32002` (`ServerNotInitialized`)**를 반환해야 합니다. `exit`를 제외한 Notification은 응답 없이 무시합니다.
2. **`initialize` 응답과 `initialized` 알림의 분리**: 서버는 `initialize` 응답(`InitializeResult`)을 보내기 전에 클라이언트로 임의의 요청이나 알림을 보내서는 안 됩니다(`window/showMessage`, `window/logMessage`, `telemetry/event`, `window/showMessageRequest`와 `workDoneToken`이 전달된 경우의 `$/progress`만 예외 허용). 클라이언트가 `InitializeResult`를 처리하고 준비를 마친 뒤 `initialized` 알림을 보내야 비로소 양방향 통신이 완전히 열립니다. 서버가 주도하는 `client/registerCapability` 요청도 이 시점 이후에 보냅니다.
3. **`shutdown`과 `exit`의 2단계 종료**: 종료를 요청(`shutdown`)과 알림(`exit`)으로 나눈 이유는 서버가 열려 있는 파일 핸들이나 인덱스를 정리하고, 클라이언트가 그 완료를 확인한 뒤 프로세스를 끝내기 위해서입니다.
   - 서버는 `shutdown` 요청을 받으면 리소스를 정리하고 `result: null`로 응답합니다. 이후 들어오는 모든 요청은 **`-32600` (`InvalidRequest`)**으로 거절해야 하며, 클라이언트는 `exit` 알림 외의 메시지를 보내지 않아야 합니다.
   - `shutdown`을 거친 뒤 `exit` 알림을 받은 서버는 프로세스 종료 코드 **`0`**으로 정상 종료합니다.
   - 반면 `shutdown` 없이 `exit` 알림만 받았다면 비정상 종료로 간주해 종료 코드 **`1`**을 반환해야 합니다.

이 규칙 덕분에 클라이언트는 서버 프로세스의 exit code만 확인해도 정상적인 종료 절차를 밟았는지, 초기화 실패나 강제 종료였는지 구분할 수 있습니다.

## 정적·동적 기능 협상과 선택 기준

모든 에디터와 언어 서버가 LSP 3.17·3.18의 수십 개 기능을 전부 지원하지는 않습니다. 그래서 LSP는 세션 시작 시 서로 지원하는 기능을 선언하는 **Capability Negotiation**을 제공합니다.

### 정적 등록 (Static Registration)

클라이언트는 `initialize` 요청의 `params.capabilities`(`ClientCapabilities`)에 자신이 렌더링·처리할 수 있는 기능과 세부 옵션(예: 계층적 문서 심볼 지원 여부, 스니펫 완성 지원 여부)을 담아 보냅니다. 서버는 이를 보고 자신이 제공할 기능을 `InitializeResult.capabilities`(`ServerCapabilities`)에 선언해 응답합니다.

```json
{
  "capabilities": {
    "textDocumentSync": 2,
    "hoverProvider": true,
    "definitionProvider": true,
    "completionProvider": {
      "triggerCharacters": [".", ":"]
    }
  }
}
```

### 동적 등록 (Dynamic Registration)

초기화 시점에는 어떤 파일 패턴을 감시해야 할지 모르거나, 워크스페이스 설정 파일이 바뀐 뒤에야 특정 기능을 켜고 꺼야 하는 경우도 있습니다. 이때 서버는 `initialized` 알림을 받은 뒤 클라이언트에 **`client/registerCapability`** 요청을 보내 런타임에 기능을 등록하고, 필요 없어지면 `client/unregisterCapability`로 해제할 수 있습니다.

```json
{
  "jsonrpc": "2.0",
  "id": 10,
  "method": "client/registerCapability",
  "params": {
    "registrations": [
      {
        "id": "watch-kotlin-files",
        "method": "workspace/didChangeWatchedFiles",
        "registerOptions": {
          "watchers": [{ "globPattern": "**/*.kt" }]
        }
      }
    ]
  }
}
```

두 방식의 차이와 선택 기준을 정리하면 다음과 같습니다.

| 기준 | 정적 등록 (`InitializeResult`) | 동적 등록 (`client/registerCapability`) |
| :--- | :--- | :--- |
| **등록 시점** | `initialize` 응답 시 1회 고정 | `initialized` 이후 세션 중 언제든 등록·해제 가능 |
| **선행 조건** | 모든 LSP 클라이언트 기본 지원 | 클라이언트가 해당 기능에 `dynamicRegistration: true` 선언 필수 |
| **적용 범위 제어** | 서버 전체에 일괄 적용 | `documentSelector`나 `watchers`로 파일·언어별 세밀한 조건 지정 |
| **구현 복잡도** | 낮음 (추가 왕복·상태 관리 불필요) | 높음 (등록 ID 추적, 해제 처리, 클라이언트 미지원 폴백 필요) |

**동적 등록을 쓰지 말아야 하는 경우**도 분명합니다. 첫째, 클라이언트가 `ClientCapabilities`에서 해당 기능의 `dynamicRegistration: true`를 명시하지 않았다면 `client/registerCapability` 요청은 실패하거나 무시됩니다. 둘째, 단일 언어의 고정된 문법 분석만 제공하는 경량 서버라면 굳이 동적 등록을 도입해 초기화 이후 왕복과 등록 ID 상태 관리를 늘릴 필요가 없습니다. 파일 감시(`workspace/didChangeWatchedFiles`)나 다중 언어·설정 파일 연동처럼 런타임 조건이 바뀌는 기능에만 선별적으로 적용하는 편이 안전합니다.

## 프로토콜 구현·디버깅 시 자주 만나는 운영 함정

스펙을 읽고 직접 언어 서버나 클라이언트를 연동해 보면, 기능 구현보다 프로토콜 경계에서 발생하는 사소한 위반 때문에 통신이 멈추는 일이 잦습니다.

> **주의: `stdio` 모드에서 `stdout`은 프로토콜 전용 채널입니다.**
> 언어 서버 코드나 내부 라이브러리가 `println()`, `console.log()`, `print()`로 디버그 문자열을 `stdout`에 한 줄이라도 출력하면 클라이언트의 `Content-Length` 헤더 파서가 즉시 깨집니다. 모든 진단 로그는 반드시 **`stderr`**로 보내거나 LSP 표준 알림인 **`window/logMessage`**로 전송해야 합니다.
{: .prompt-warning }

실무에서 언어 서버나 커스텀 클라이언트를 점검할 때 아래 항목을 순서대로 확인하면 초기 연동 오류의 대부분을 빠르게 잡을 수 있습니다.

- **프레이밍 바이트 검산**: `Content-Length`가 문자열 길이가 아니라 UTF-8 바이트 길이(`len(body.encode("utf-8"))`)인지, 헤더 끝 구분자가 `\n\n`이 아니라 `\r\n\r\n`인지 확인합니다.
- **`stdout` 오염 차단**: 런타임 초기화 배너, 로깅 프레임워크(Logback, SLF4J 등)의 기본 콘솔 어펜더가 `System.out` 대신 `System.err`를 가리키도록 설정합니다.
- **초기화 전 요청 가드**: `initialize` 완료 전 들어온 요청에 `-32002 (ServerNotInitialized)`를 반환하고, 일반 알림은 안전하게 드롭하는지 검증합니다.
- **2단계 종료와 좀비 프로세스 방지**: `shutdown` 후 `exit` 시 exit code `0`, `shutdown` 없이 `exit` 시 exit code `1`을 반환하고, `stdin` EOF(클라이언트 비정상 종료) 감지 시 서버가 스스로 종료되도록 처리합니다.
- **동적 등록 폴백**: `client/registerCapability`를 호출하기 전에 `ClientCapabilities`의 `dynamicRegistration` 플래그를 확인하고, `false`이거나 생략된 경우 정적 등록으로 폴백합니다.

## 참고 자료

{% linkpreview "https://microsoft.github.io/language-server-protocol/specifications/lsp/3.18/specification/" %}

{% linkpreview "https://www.jsonrpc.org/specification" %}
