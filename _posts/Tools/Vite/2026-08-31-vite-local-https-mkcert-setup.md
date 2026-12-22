---
title: "로컬 개발 환경 HTTPS 구성을 위한 mkcert 및 vite-plugin-basic-ssl 설정"
description: "보안 컨텍스트 API, Secure 쿠키, HTTP/2 ALPN 협상을 검증하기 위해 Vite 로컬 HTTPS를 구성하는 vite-plugin-basic-ssl과 mkcert의 차이점, 보안 주의사항, curl 검증법을 정리합니다."
date: 2026-08-31 12:00:00 +0900
tags: [vite, https, dev-server, security]
alt_url: /en/posts/vite-local-https-mkcert-setup/
mermaid: true
---

> OAuth 콜백 URL, `SameSite=None; Secure` 쿠키, 사내 LAN 호스트명 기반 모바일 테스트, 그리고 HTTP/2 멀티플렉싱을 로컬에서 재현하려면 Vite 개발 서버에 HTTPS가 필요합니다. 이 글에서는 `vite-plugin-basic-ssl`과 `mkcert`의 차이와 트레이드오프를 비교하고, 신뢰할 수 있는 로컬 인증서를 발급해 `curl`로 ALPN `h2` 협상까지 검증하는 절차를 정리합니다.

---

## 1. 배경: 로컬 개발 환경에서 HTTPS가 필요한 이유

과거에는 SSL/TLS 인증서를 스테이징이나 프로덕션 배포 시점에만 적용하곤 했습니다. 최신 브라우저는 루프백 주소(`http://localhost`, `http://127.0.0.1`)를 예외적으로 신뢰 가능한 출처로 취급해 일부 API를 허용하지만, 실무 개발에서는 일반 HTTP만으로 재현할 수 없는 제약이 빠르게 나타납니다.

1. **보안 컨텍스트(Secure Context) 필수 API와 LAN 테스트**:
   - `navigator.serviceWorker`(PWA 오프라인 캐싱), `window.crypto.subtle`(Web Crypto), `navigator.geolocation`, `navigator.mediaDevices.getUserMedia`(카메라·마이크)는 보안 컨텍스트를 요구합니다.
   - PC 브라우저의 `localhost`에서는 동작하더라도, 같은 Wi-Fi 망의 스마트폰이나 사내 커스텀 호스트명(`local.my-app.internal`)으로 접속하는 순간 HTTP에서는 해당 API가 모두 차단됩니다.
2. **OAuth 콜백과 보안 쿠키 정책**:
   - 외부 OAuth 2.0 및 소셜 로그인 제공자가 리다이렉트 URI로 `https://`만 허용하는 경우가 많습니다.
   - 백엔드가 발급하는 `SameSite=None; Secure` 쿠키나 `__Host-` 접두사 쿠키는 HTTPS 연결이 아니면 브라우저가 저장을 거부합니다.
3. **HTTP/2 프로토콜 검증**:
   - 최신 브라우저는 TLS 암호화 채널 위의 ALPN(Application-Layer Protocol Negotiation)을 통해서만 HTTP/2(`h2`) 멀티플렉싱을 협상합니다.

---

## 2. `vite-plugin-basic-ssl`과 `mkcert` 비교 및 선택 기준

Vite 개발 서버에서 HTTPS를 켜는 대표적인 방법은 자체 서명 인증서를 쓰는 `vite-plugin-basic-ssl`과 로컬 루트 CA를 설치하는 `mkcert` 두 가지입니다.

| 비교 항목 | `vite-plugin-basic-ssl` | `mkcert` (+ `vite-plugin-mkcert`) |
| :--- | :--- | :--- |
| **인증서 유형** | 임의 생성 자체 서명 인증서 (Self-signed) | 로컬 신뢰 루트 CA(Root CA) 서명 인증서 |
| **설정 복잡도** | 매우 낮음 (패키지 설치 후 플러그인 등록) | 중간 (최초 1회 로컬 루트 CA 등록 필요) |
| **브라우저 경고** | 보안 경고 화면 수동 우회 필요 | 경고 없음 (시스템 트러스트 스토어 신뢰) |
| **모바일·외부 기기** | 자체 서명 인증서 거부로 테스트 어려움 | 공개 CA 인증서(`rootCA.pem`) 1회 설치 시 신뢰 |
| **권장 사용처** | 일회성 프로토타이핑, 단기 프로토콜 확인 | 일상적인 OAuth·쿠키·모바일 통합 개발 |

`vite-plugin-basic-ssl`은 빠르게 TLS를 띄우기 좋지만, 브라우저를 열 때마다 경고 화면을 넘겨야 하고 일부 HTTP 클라이언트나 모바일 웹뷰에서는 예외 허용 자체가 불가능합니다. 반복적인 인증·모바일 테스트가 필요한 팀 프로젝트라면 `mkcert` 쪽이 유지보수 비용이 낮습니다.

### 언제 로컬 HTTPS를 쓰지 말아야 하는가

모든 Vite 프로젝트에 무조건 로컬 HTTPS를 기본값으로 강제할 필요는 없습니다.

- **순수 정적 UI·컴포넌트 라이브러리 개발**: OAuth 콜백, `Secure` 쿠키, 카메라·위치 API, LAN 모바일 테스트가 전혀 없는 프로젝트라면 일반 `http://localhost:5173`이 온보딩 마찰 없이 가장 단순합니다.
- **시스템 트러스트 스토어 수정이 제한된 사내 보안 환경**: 개발 장비의 OS 키체인에 사용자 루트 CA(`mkcert -install`)를 등록하는 것이 사내 보안 정책으로 금지되어 있다면, `mkcert` 대신 사내 발급 개발 인증서나 격리된 리버스 프록시 환경을 사용해야 합니다.

---

## 3. `mkcert` 기반 로컬 CA 구축과 Vite 연동

`mkcert`는 개발자 머신 전용 루트 CA를 생성해 OS 신뢰 저장소(macOS Keychain, Firefox NSS DB 등)에 등록한 뒤, 원하는 호스트명에 맞는 개발 인증서를 즉시 서명해 줍니다.

```mermaid
flowchart TD
    A["mkcert 설치"] --> B["로컬 루트 CA 등록 (mkcert -install)"]
    B --> C["호스트별 인증서·키 발급"]
    C --> D["vite.config.ts server.https 연동"]
    D --> E["브라우저 경고 없는 HTTPS 접속"]
```

### 3.1 `mkcert` 설치 및 인증서 발급

macOS 환경에서는 Homebrew로 설치한 뒤 최초 1회 루트 CA를 등록하고 프로젝트 루트에 인증서를 발급합니다.

```bash
# 1. mkcert 설치
brew install mkcert

# 2. 로컬 루트 CA를 시스템 키체인에 설치 (최초 1회만 실행)
mkcert -install

# 3. 프로젝트 루트에 localhost 전용 인증서 및 개인키 생성
mkcert localhost 127.0.0.1 ::1
```

명령을 실행하면 `localhost.pem`(공개 인증서)과 `localhost-key.pem`(개인키) 파일이 생성됩니다.

> **보안 함정 주의**: 프로젝트에 생성된 `*-key.pem` 개인키 파일은 절대 Git 저장소에 커밋하지 말고 `.gitignore`에 추가해야 합니다. 특히 `mkcert -CAROOT` 경로에 저장되는 **로컬 루트 CA 개인키(`rootCA-key.pem`)는 절대 팀원이나 외부에 공유하면 안 됩니다.** 이 키가 유출되면 해당 CA를 신뢰하는 기기에서 임의의 도메인 인증서를 위조할 수 있으므로, 팀원은 각자 자신의 머신에서 `mkcert -install`을 실행해 독립된 로컬 CA를 생성해야 합니다.
{: .prompt-warning }

### 3.2 `vite.config.ts`에 SSL 인증서 직접 연동

발급한 인증서와 개인키를 Node.js `fs` 모듈로 읽어 `server.https`에 전달합니다.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import fs from 'node:fs';
import path from 'node:path';

export default defineConfig({
  server: {
    port: 5173,
    https: {
      key: fs.readFileSync(path.resolve(__dirname, 'localhost-key.pem')),
      cert: fs.readFileSync(path.resolve(__dirname, 'localhost.pem'))
    }
  }
});
```

### 3.3 `vite-plugin-mkcert`를 활용한 자동화

팀원마다 인증서 파일을 직접 생성하는 번거로움을 줄이고 싶다면 `vite-plugin-mkcert` 플러그인을 사용할 수 있습니다. 설치된 Vite 및 플러그인 버전에 따라 `server.https` 타입 정의가 달라질 수 있으므로, 도입 시 현재 설치된 버전의 타입과 호환되는지 확인합니다.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import mkcert from 'vite-plugin-mkcert';

export default defineConfig({
  plugins: [
    mkcert({
      hosts: ['localhost', '127.0.0.1', 'local.my-app.internal']
    })
  ],
  server: {
    port: 5173,
    https: true // 플러그인이 자동으로 인증서를 주입함
  }
});
```

---

## 4. HTTP/2 프로토콜 협상과 ALPN 동작 원리

Vite 개발 서버에 HTTPS를 활성화하면 부수적으로 **HTTP/2 멀티플렉싱(Multiplexing)**을 활용할 수 있습니다. HTTP/1.1에서는 브라우저가 동일 호스트당 동시 TCP 연결을 보통 6개로 제한하기 때문에, 네이티브 ESM 환경에서 수십~수백 개의 모듈을 불러올 때 연결 대기열이 생길 수 있습니다.

```mermaid
sequenceDiagram
    autonumber
    actor Client as 브라우저 / curl
    participant TLS as TLS 핸드셰이크 (ALPN)
    participant Vite as Vite HTTPS 서버
    Client->>TLS: Client Hello (ALPN: h2, http/1.1)
    TLS->>Vite: mkcert 인증서 검증
    Vite-->>TLS: Server Hello (ALPN: h2 수락)
    TLS-->>Client: TLS 세션 확립
    Client->>Vite: 단일 TCP에서 main.tsx, App.tsx 병렬 요청
    Vite-->>Client: 다중 스트림 프레임 응답 (200 OK)
```

TLS 핸드셰이크 중 ALPN 확장을 통해 `h2`가 협상되면 단일 TCP 연결 위에서 여러 모듈 요청이 병렬 스트림으로 오갑니다. 다만 HTTP/2는 네트워크 연결 큐잉을 줄여 줄 뿐이며, Vite 설정에 특정 `server.proxy` 옵션을 결합하면 프로토콜이 HTTP/1.1로 폴백될 수 있으므로 URL이 `https://`라는 이유만으로 HTTP/2가 적용됐다고 가정하지 말고 실제 핸드셰이크를 확인해야 합니다.

---

## 5. 인증서 발급과 HTTP/2 ALPN 협상 검증

설정이 완료되면 **(1) 로컬 CA 등록 및 인증서 생성**과 **(2) `curl` 기반 TLS 신뢰·ALPN 협상**을 분리해 확인합니다.

### 5.1 `mkcert` 로컬 CA 설치 및 인증서 발급 검증

`mkcert -install`로 시스템 트러스트 스토어에 로컬 루트 CA를 등록하고 `localhost` 인증서를 발급한 터미널 출력입니다.

![mkcert를 활용한 로컬 루트 CA 시스템 등록 및 localhost 인증서 발급](/assets/images/2026-08-31/mkcert-local-ca-install-terminal.png)
_그림 1. `mkcert -install`을 통해 로컬 루트 CA를 등록하고 `localhost.pem` 및 개인키를 발급한 터미널 출력._

모바일 기기에서 LAN IP(예: `192.168.0.x`)로 접속해 테스트하려면 `localhost` 인증서만으로는 호스트명이 일치하지 않으므로, 인증서 발급 명령에 해당 LAN IP를 함께 포함하고 모바일 기기에는 개인키가 아닌 공개 루트 인증서(`rootCA.pem`)만 설치해야 합니다.

### 5.2 HTTP/2 ALPN 협상 및 SSL 신뢰 검증 (`curl`)

개발 서버(`https://localhost:5173/`)를 띄운 상태에서 `curl -Iv --http2 https://localhost:5173/` 명령으로 인증서 검증과 HTTP/2 수락 여부를 확인합니다.

![Vite HTTPS 개발 서버에 대한 HTTP/2 ALPN 협상 및 SSL 검증](/assets/images/2026-08-31/vite-https-http2-curl-verify-terminal.png)
_그림 2. `curl -Iv --http2` 출력에서 확인한 `* ALPN: server accepted h2`, `* SSL certificate verify ok.`, `HTTP/2 200` 응답._

로그에 `* SSL certificate verify ok.`와 `* ALPN: server accepted h2`, 그리고 `HTTP/2 200`이 함께 출력되어야 인증서 신뢰와 HTTP/2 협상이 모두 정상 동작하는 것입니다. `-k` 옵션을 붙이면 인증서 검증을 건너뛰게 되므로 검증 단계에서는 반드시 제외해야 합니다. 프록시와 함께 HTTPS를 구성한다면 [Vite server.proxy CORS 및 인증 쿠키 포워딩](/posts/vite-server-proxy-cors-cookie-handling/) 설정 후에도 ALPN과 쿠키 전달이 유지되는지 함께 점검하세요.

---

## 6. 정리 및 팀 적용 체크리스트

로컬 HTTPS는 OAuth 콜백, `Secure` 쿠키, LAN 모바일 테스트, HTTP/2 동작을 배포 전에 정확히 검증할 수 있게 해 줍니다. 팀 전체가 안전하고 재현 가능하게 사용하려면 아래 네 가지를 기준으로 정리해 두는 편이 좋습니다.

- [ ] `.gitignore`에 `*-key.pem`, `localhost*.pem` 패턴을 등록해 인증서와 개인키가 저장소에 커밋되지 않도록 차단했는가?
- [ ] 팀 온보딩 문서나 `package.json` 스크립트에 각 개발자가 자신의 머신에서 `mkcert -install`을 실행하도록 안내하고, `rootCA-key.pem`을 절대 공유하지 않도록 명시했는가?
- [ ] 모바일·LAN 테스트가 필요한 경우 실제 접속 호스트명 또는 LAN IP를 `mkcert` 발급 대상에 포함했는가?
- [ ] `curl -Iv --http2 https://localhost:5173/`(단 `-k` 미사용)으로 인증서 신뢰(`SSL certificate verify ok`)와 ALPN(`h2`) 협상을 직접 확인했는가?

{% linkpreview "https://github.com/FiloSottile/mkcert" %}

{% linkpreview "https://developer.mozilla.org/en-US/docs/Web/Security/Secure_Contexts" %}
