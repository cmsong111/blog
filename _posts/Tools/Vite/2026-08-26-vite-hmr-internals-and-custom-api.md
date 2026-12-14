---
title: "Vite HMR 모듈 그래프 전파 원리와 import.meta.hot API 활용"
description: "Vite v8.4.3 소스를 기준으로 chokidar 감지, EnvironmentModuleGraph 무효화, propagateUpdate 경계 탐색, WebSocket 전송과 import.meta.hot API 활용법을 정리합니다."
date: 2026-08-26 12:00:00 +0900
tags: [vite, dev-server, websocket, dx]
alt_url: /en/posts/vite-hmr-internals-and-custom-api/
mermaid: true
---

> Vite의 Hot Module Replacement(HMR)는 파일 변경 시 전체 번들을 다시 묶지 않고, 모듈 그래프에서 영향을 받는 경계만 계산해 WebSocket으로 교체 페이로드를 보냅니다. 이 글은 `vitejs/vite` v8.4.3 소스를 기준으로 파일 감지, `EnvironmentModuleGraph` 무효화, `propagateUpdate` 탐색, WebSocket 전송과 `import.meta.hot` 흐름을 정리합니다.

> 내부 구현은 `vitejs/vite` `v8.4.3`(`hmr.ts`, `moduleGraph.ts`, `environment.ts`, `ws.ts`, `client.ts`, `shared/hmr.ts`)을 기준으로 확인했습니다.
{: .prompt-info }

---

## 1. 번들러 HMR과 Vite ESM HMR의 구조적 차이와 실행 경로

전통적인 번들러 개발 서버는 앱 전체를 메모리 청크로 묶어 서빙합니다. 파일 하나를 고쳐도 의존성 트리를 재순회해 관련 청크를 다시 패키징하므로, 모듈이 수천 개로 늘면 HMR 지연이 수 초 이상으로 커집니다. 특히 공용 유틸리티처럼 하위 참조가 많은 파일을 건드리면 재번들링 범위가 급격히 넓어집니다.

Vite는 [Vite 네이티브 ESM 아키텍처](/posts/vite-native-esm-architecture/)처럼 브라우저가 요청한 모듈만 온디맨드로 변환해 응답합니다. 파일이 바뀌면 해당 노드만 무효화한 뒤 `importers`를 따라 올라가 업데이트를 수용하는 가장 가까운 경계(Boundary)를 찾습니다. 따라서 갱신 비용은 프로젝트 전체 크기가 아니라 수정 파일에서 HMR 경계까지의 그래프 깊이에 비례합니다.

`vitejs/vite` v8.4.3의 HMR은 여섯 단계로 이어집니다. `chokidar`가 변경을 감지하면 `handleHMRUpdate`가 설정 재시작 여부를 거르고 환경별 `hotUpdate` 훅을 실행합니다. 이어 `updateModules`가 `propagateUpdate`로 경계를 찾으며 `EnvironmentModuleGraph.invalidateModule`로 캐시를 비우고, `hot.send`가 WebSocket 페이로드를 보내면 `/@vite/client`와 `HMRClient`가 `dispose` 정리 후 동적 `import()`로 모듈을 교체합니다.

```mermaid
flowchart TD
    Watch["chokidar 파일 변경 감지"] --> Hook["handleHMRUpdate / hotUpdate 훅"]
    Hook --> Graph["EnvironmentModuleGraph 무효화"]
    Graph --> Prop["propagateUpdate 경계 탐색"]
    Prop -->|"경계 발견"| Ws["hot.send WebSocket update 전송"]
    Prop -->|"루트 도달 / 불가"| Reload["full-reload 전송"]
    Ws --> Client["HMRClient dispose 후 동적 import"]
```

React Fast Refresh나 Vue SFC 플러그인은 컴포넌트 경계를 자동 등록합니다. 반면 타이머, WebSocket 클라이언트, 바닐라 스토어, 개발용 브리지는 `import.meta.hot`을 직접 다뤄야 누수와 상태 유실을 막습니다.

---

## 2. 파일 변경 감지에서 환경별 모듈 그래프 무효화까지

파일 감시는 `server/index.ts`의 `createServer`에서 시작합니다. `server.watch !== null`이면 루트, `configFileDependencies`, 현재 모드의 `.env`를 `chokidar.watch`로 감시합니다. 수정 시 `onFileChange`가 `watchChange`와 `moduleGraph.onFileChange(file)`를 호출한 뒤 `handleHMRUpdate('update', file, server)`를 실행합니다. 생성·삭제는 `onFileAddUnlink`가 담당하며, 삭제 시 `onFileDelete`가 자식 모듈의 `importers`에서 자신을 제거합니다.

`hmr.ts`의 `handleHMRUpdate`는 탐색 전 세 예외를 거릅니다. ① `vite.config.*`·설정 의존성·`.env` 변경 시 `restartServerWithUrls`로 서버를 재시작합니다. ② `normalizedClientDir` 수정 시 모든 환경에 `full-reload`를 보냅니다. ③ `readModifiedFile`은 저장 직후 빈 버퍼 경합(`#610`)을 막기 위해 최대 10회 × 10ms 동안 `mtimeMs`를 폴링한 뒤 다시 읽습니다.

Vite v8.4.3의 **Environment API**에서는 `server.environments`의 각 `DevEnvironment`(`client`, `ssr` 등)가 독립된 `EnvironmentModuleGraph`와 `hot` 채널을 가집니다. `handleHMRUpdate`는 환경별 `getModulesByFile(file)`로 노드를 모으고, `create` 이벤트에서는 `_hasResolveFailedErrorModules`도 합쳐 깨진 import를 복구합니다. 플러그인은 `order: 'pre' | 'post'` 순으로 `hotUpdate`를 실행하며(구 `handleHotUpdate`는 `client` `update`만 하위 호환 및 폐기 경고), `hotUpdateEnvironments`가 기본 `Promise.all`로 모든 환경을 병렬 갱신합니다. 훅 전체 순서는 [Vite 플러그인 라이프사이클 훅 정리](/posts/vite-plugin-lifecycle-hooks-overview/)를 참고할 수 있습니다.

`moduleGraph.ts`의 `EnvironmentModuleGraph`는 `urlToModuleMap`, `idToModuleMap`, `etagToModuleMap`, `fileToModulesMap`(`?raw`·`?url`·SFC 분기 조회) 네 맵을 유지합니다. `invalidateModule`은 수정 모듈을 `'HARD_INVALIDATED'`로 비우지만, 정적 import 상위 JS `importer`(`staticImportedUrls?.has(mod.url)` && `type === 'js'`)는 `softInvalidate = true`로 직전 `transformResult`를 보존해 다음 요청에서 `?t=` 타임스탬프만 교체합니다. 직접 CSS와 감시·glob 의존성은 하드 무효화합니다.

---

## 3. propagateUpdate 경계 탐색과 순환 의존성 처리

`importAnalysis.ts`는 `import.meta.hot`을 감지하면 `__vite__createHotContext`를 주입하고 `lexAcceptedHmrDeps`·`lexAcceptedHmrExports`로 인자를 스캔합니다. 5상태 경량 렉서(`LexerState`)를 쓰므로 문자열 리터럴·배열은 의존성 수용(`false`), 콜백·빈 인자는 자체 수용(`true`)으로 판정하며 변수나 `${...}` 보간은 즉시 에러를 던집니다. 결과는 `updateModuleInfo`로 `isSelfAccepting`, `acceptedHmrDeps`, `acceptedHmrExports`, `importedBindings`에 기록됩니다.

`updateModules`는 변경 노드마다 `propagateUpdate`를 호출해 다섯 분기로 탐색합니다.

1. **미분석 중단**: `node.id`가 있으나 `isSelfAccepting === undefined`이면 미로드 모듈(`#7561`)이므로 `false`를 반환합니다.
2. **자체 수용**: `isSelfAccepting`이 참이면 `{ boundary: node, acceptedVia: node }`를 추가하고 종료합니다.
3. **부분 Export 수용**: `acceptedHmrExports`가 있으면 자신을 먼저 경계에 넣고, `importer`의 `importedBindings`가 모두 수용되면(`areAllImportsAccepted`) 해당 브랜치를 멈춥니다.
4. **데드엔드**: 자체·부분 수용이 아니고 `importers.size === 0`이면 `true`를 반환해 `needFullReload`를 켭니다.
5. **상위 수용·재귀**: `importer.acceptedHmrDeps.has(node)`이면 `{ boundary: importer, acceptedVia: node }`로 멈추고, 아니면 `currentChain` 밖의 `importer`로 재귀합니다.

경계마다 `isNodeWithinCircularImports`가 순환 고리를 검사해 `isWithinCircularImport: true`를 싣습니다. 순환 고리 안의 동적 `import()`는 TDZ 오류가 날 수 있으므로, 클라이언트는 실패 시 `vite --debug hmr` 안내와 함께 `pageReload()`로 복구합니다.

| 경계 유형 | 서버 메타데이터 | 페이로드 `path` / `acceptedPath` | 상위 전파 |
| :--- | :--- | :--- | :--- |
| **자체 수용** | `isSelfAccepting: true` | `node.url` / `node.url` | 즉시 중단 |
| **의존성 수용** | `acceptedHmrDeps.has(node)` | `importer.url` / `node.url` | `importer`에서 중단 |
| **부분 Export** | `acceptedHmrExports` + `importedBindings` | `node.url` / `node.url` | 바인딩 전체 수용 시 중단 |
| **HTML / 데드엔드** | `importers.size === 0` 또는 비-JS `.html` | `type: 'full-reload'` | 전체 새로고침 |
| **순환 참조 경계** | `isWithinCircularImport: true` | `js-update` + 순환 플래그 | 실패·`invalidate` 시 리로드 |

---

## 4. WebSocket 채널 전송과 브라우저 HMRClient 실행 흐름

`updateModules`는 `NormalizedHotChannel`(`hot.send`)로 페이로드를 보냅니다. `ws.ts`는 일반 채널에 `vite-hmr` 서브프로토콜을 쓰며, 업그레이드 전 `token` 쿼리를 `crypto.timingSafeEqual`로 검증해 CSWSH를 막습니다. 재시작 확인용 `vite-ping`은 토큰 없이 허용합니다. `normalizeHotChannel`은 `server.hmr: false`여도 `connected`, `ping`, `custom`, `error`는 통과시키고 `update`만 차단합니다.

```typescript
// packages/vite/src/node/server/hmr.ts updateModules()가 발행하는 update 페이로드
{
  type: 'update',
  updates: [
    {
      type: 'js-update',
      timestamp: 1787625600123,
      path: '/src/features/counter.ts',
      acceptedPath: '/src/features/counter.ts',
      explicitImportRequired: false,
      isWithinCircularImport: false,
      firstInvalidatedBy: undefined
    }
  ]
}
```

`client.ts`는 프록시 포트 추론 실패 시 `hmrPort`가 미지정이면 `directSocketHost`로 1회 폴백하며, 연결이 끊어지면 `SharedWorker`(또는 메인 스레드)가 탭이 `visible`일 때만 1초마다 `vite-ping`을 보내고 복구 시 `location.reload()`합니다.

`handleMessage`가 `update`를 받으면 `vite:beforeUpdate`를 알리고, 초기 컴파일 에러 오버레이가 떠 있던 첫 업데이트(`isFirstUpdate && hasErrorOverlay()`)는 즉시 `location.reload()`합니다. 정상 `js-update`는 `shared/hmr.ts`의 `HMRClient.queueUpdate`가 `await Promise.resolve()`로 배치를 묶어 `Promise.all` 완료 후 서버 순서대로 적용합니다. `fetchUpdate`는 ① 미로드 청크 조기 반환(`#721`) → ② `qualifiedCallbacks` 스냅샷 → ③ `disposeMap` `await` 정리 → ④ `?t=`(또는 `import&t=`) 동적 `import()` → ⑤ `currentFirstInvalidatedBy` 설정 후 콜백 실행 순입니다. CSS는 `updateStyle`이 내용이 바뀐 `<style>`만 갱신해 SSR 폰트 깜빡임을 막고, `<link>`는 `cloneNode()`로 새 태그를 먼저 로드한 뒤 기존 태그를 제거해 FOUC를 방지합니다.

---

## 5. import.meta.hot API 실무 구현과 상태·리소스 제어

모듈 교체로 `new HMRContext`가 생성되면 이전 `callbacks`와 `ctxToListenersMap`의 구 리스너는 자동 비워지지만 `dataMap`은 유지되어 `hot.data`로 상태를 넘깁니다. 핵심 메서드는 다섯 가지입니다.

- `accept()`: 빈 인자·콜백은 자체 수용, 문자열 리터럴·배열은 의존성 수용입니다.
- `acceptExports(names, cb)`: 일부 export만 교체 가능할 때 상위 전파를 줄입니다.
- `dispose(cb)`: 교체·제거 직전 타이머·소켓·리스너를 정리하고 `data`에 상태를 저장합니다.
- `prune(cb)`: `updateModuleInfo`가 `noLongerImported`를 반환하면 `handlePrunedModules`가 `prune`을 보내고, `prunePaths`가 `dispose` → `prune` → `dataMap.delete` 순으로 정리합니다.
- `invalidate(message)`: 호환 불가 변경 시 `vite:invalidate`를 보내면 `DevEnvironment.invalidateModule`이 `lastHMRInvalidationReceived`로 멀티 탭 중복을 합쳐 `mod.importers`에 `updateModules`를 재실행합니다. 순환 참조로 `firstInvalidatedBy`에 다시 닿으면 `full-reload`합니다.

```typescript
// src/services/heartbeatSession.ts
interface SessionSnapshot {
  schemaVersion: number;
  userId: string;
  pingCount: number;
}

const CURRENT_SCHEMA = 2;
const restored = import.meta.hot?.data.snapshot as SessionSnapshot | undefined;
export const session: SessionSnapshot =
  restored && restored.schemaVersion === CURRENT_SCHEMA
    ? restored
    : { schemaVersion: CURRENT_SCHEMA, userId: 'usr_guest', pingCount: 0 };

let timerId: number | null = null;

export function startHeartbeat(): void {
  if (timerId !== null) return;
  timerId = window.setInterval(() => {
    session.pingCount += 1;
    console.log(`[Heartbeat] user=${session.userId} count=${session.pingCount}`);
  }, 3000);
}

export function stopHeartbeat(): void {
  if (timerId !== null) {
    window.clearInterval(timerId);
    timerId = null;
  }
}

startHeartbeat();

if (import.meta.hot) {
  import.meta.hot.dispose((data) => {
    stopHeartbeat();
    data.snapshot = session;
  });

  import.meta.hot.prune((data) => {
    stopHeartbeat();
    delete data.snapshot;
    console.log('[HMR] heartbeatSession pruned from module graph.');
  });

  import.meta.hot.accept((newModule) => {
    if (!newModule || newModule.session.schemaVersion !== CURRENT_SCHEMA) {
      import.meta.hot?.invalidate('Session module or schema changed');
    }
  });
}
```

| 상황 | 권장 방식 | 이유 |
| :--- | :--- | :--- |
| React·Vue·Svelte 컴포넌트 | **프레임워크 공식 플러그인 위임** | Fast Refresh·SFC 플러그인이 상태·경계를 자동 주입 |
| 모듈 스코프 타이머·소켓·리스너 | **`hot.dispose()` + `hot.prune()`** | 정리 누락 시 교체마다 이전 리소스 중복 실행 |
| 상태 유지가 필요한 바닐라 스토어 | **`hot.data` + `hot.accept()`** | 메모리 `dataMap`으로 네트워크 없이 상태 승계 |
| 호환 불가한 설정·스키마 변경 | **`hot.accept()` 내 `hot.invalidate()`** | 문제 변경만 상위 경계·리로드로 에스컬레이션 |
| 순수 유틸리티·타입·상수 모듈 | **직접 `hot.accept()` 금지** | 상위 호출자가 새 export를 받도록 전파 유지 |

**언제 `import.meta.hot`을 쓰지 말아야 하는가**도 분명합니다. 순수 유틸리티·상수 파일에 `hot.accept()`를 넣으면 상위 전파가 끊겨 기존 소비자가 이전 참조를 붙잡는 버그가 생깁니다. 프레임워크 컴포넌트에도 수동 `accept()`를 겹쳐 쓰지 않습니다.

---

## 6. 커스텀 WebSocket 이벤트 브리지와 실행 결과 검증

플러그인의 `configureServer(server)`에서 `server.hot`(`server.environments.client.hot`, 별칭 `server.ws`)의 `on`/`send`로 양방향 개발 채널을 엽니다. 단일 탭 회신은 `client.send`, 전체 브로드캐스트는 `server.hot.send`를 호출합니다.

```typescript
// plugins/hmrMetricBridgePlugin.ts
import type { Plugin, ViteDevServer } from 'vite';

export function hmrMetricBridgePlugin(): Plugin {
  return {
    name: 'vite-plugin-hmr-metric-bridge',
    configureServer(server: ViteDevServer) {
      server.hot.on('app:client-metric', (data, client) => {
        console.log('[vite:custom-ws] Received metric from client:', data);
        client.send('app:server-ack', {
          status: 'SUCCESS',
          receivedAt: Date.now(),
        });
      });

      server.hot.on('vite:client:connect', () => {
        server.hot.send('app:config-sync', {
          theme: 'dark',
          featureFlags: { betaTable: true },
        });
      });
    },
  };
}
```

브라우저 최상단 `hot.on()`은 다음 HMR 시 `ctxToListenersMap`으로 자동 해제되지만, 콜백 내 동적 리스너는 `hot.off()`로 해제해야 중복 호출을 막습니다.

```typescript
// src/telemetry/hmrClientTelemetry.ts
if (import.meta.hot) {
  const onServerAck = (payload: { status: string; receivedAt: number }) => {
    console.log('[HMR Client] Server acknowledged payload:', payload);
  };
  const onConfigSync = (config: { theme: string; featureFlags: Record<string, boolean> }) => {
    console.log('[HMR Client] Syncing runtime config:', config);
  };

  import.meta.hot.on('app:server-ack', onServerAck);
  import.meta.hot.on('app:config-sync', onConfigSync);
  import.meta.hot.send('app:client-metric', {
    fps: 60,
    memoryMb: 42.1,
    route: window.location.pathname,
    timestamp: Date.now(),
  });

  import.meta.hot.dispose(() => {
    import.meta.hot?.off('app:server-ack', onServerAck);
    import.meta.hot?.off('app:config-sync', onConfigSync);
  });
}
```

경계 탐색 실패나 전체 리로드 원인은 내장 디버그 플래그로 추적합니다.

```bash
# vite:hmr 네임스페이스 디버그 로그 활성화 (경계 탐색, 순환 참조, prune 추적)
npx vite --debug hmr
```

아래는 로컬 Vite 서버에서 자체 수용 모듈(`counter.ts`) 수정 시 `js-update` 전송 로그와 커스텀 채널(`app:client-metric` → `app:server-ack`) 통신 결과입니다.

![Vite 개발 서버 HMR 파일 업데이트 및 웹소켓 통신 로그](/assets/images/2026-08-26/vite-hmr-client-ws-update-terminal.png)
_그림 1. 로컬 Vite 개발 서버에서 `counter.ts` 수정 시 자체 수용 경계를 통해 `js-update` 페이로드가 전송된 터미널 로그_

![커스텀 HMR 이벤트를 통한 클라이언트-서버 간 양방향 통신 검증](/assets/images/2026-08-26/vite-hmr-custom-event-log-terminal.png)
_그림 2. `import.meta.hot.send`와 `configureServer` 플러그인 간 커스텀 WebSocket 이벤트 송수신 터미널 로그_

---

## 7. 개발·운영 환경 주의사항과 적용 체크리스트

커스텀 HMR에서 잦은 실수는 정적 분석 제약과 DCE 누락입니다.

> **주의: `hot.accept()` 동적 인자와 프로덕션 번들 누출**
> `lexAcceptedHmrDeps`는 문자열 리터럴·배열만 허용하므로 변수나 `${name}` 보간은 변환 시점에 실패합니다. `const hot = import.meta.hot` 별칭은 프로덕션 치환(`undefined`) 후 DCE를 방해할 수 있어 반드시 `if (import.meta.hot)` 가드 안에서 호출합니다.
{: .prompt-warning }

Docker·Nginx 프록시 뒤에서 WebSocket 포트가 어긋나면 `server.hmr`(`clientPort`, `protocol`, `host`)를 명시합니다. 간헐적 전체 리로드가 반복되면 `npx vite --debug hmr`의 `circular imports detected` 체인을 보고 공유 타입·헬퍼를 리프 모듈로 분리합니다.

- **트리 셰이킹 확인**: `import.meta.hot` 분기가 `if (import.meta.hot)` 안에 있고 `vite build`에 개발 코드가 없는지 확인합니다.
- **리소스 해제 대칭성**: 타이머·전역 리스너·소켓·동적 `hot.on`마다 `hot.dispose` / `hot.prune`을 짝짓습니다.
- **상태 스키마 검증**: `hot.data` 복원 객체에 버전 키를 두고 불일치 시 `hot.invalidate()`를 호출합니다.
- **순수 모듈 경계 금지**: 유틸리티·상수·타입 파일에는 `hot.accept()`를 두지 않아 상위 전파를 유지합니다.
- **프록시·컨테이너 검증**: `server.hmr`와 `vite --debug hmr` 로그로 폴백 경고와 순환 참조 리로드를 확인합니다.

### 참고 자료

{% linkpreview "https://vite.dev/guide/api-hmr" %}

{% linkpreview "https://vite.dev/guide/api-environment" %}

{% linkpreview "https://github.com/vitejs/vite/blob/main/packages/vite/src/node/server/hmr.ts" %}
