---
title: "Vite server.warmup 옵션을 활용한 개발 서버 첫 페이지 로딩 속도 최적화"
description: "Vite 개발 서버의 On-demand 변환에서 발생하는 첫 페이지 로딩(Cold Start Waterfall) 지연을 server.warmup으로 단축하는 원리, 글롭 남용 함정, 벤치마크 결과를 정리합니다."
date: 2026-09-04 12:00:00 +0900
tags: [vite, dev-server, performance, dx]
alt_url: /en/posts/vite-server-warmup-initial-load-tuning/
mermaid: true
chart: true
---

> Vite는 서버 시작 시 전체 번들링을 생략하고 요청이 들어올 때만 파일을 변환(On-demand Transform)해 100~200ms 수준으로 빠르게 기동됩니다. 하지만 모듈이 많은 프로젝트에서는 브라우저가 첫 페이지에 접속할 때 연쇄 ESM 요청(Waterfall)이 몰리면서 화면이 수 초간 멈칫합니다. 이 글에서는 Vite 5.0에 도입된 `server.warmup`의 동작 원리, 과도한 glob 패턴의 역효과, 그리고 1,200개 컴포넌트 프로젝트에서 측정한 전후 지표를 정리합니다.

---

## 1. 배경: Vite 개발 서버 기동 시간과 첫 페이지 로딩의 괴리

Vite는 개발 서버를 띄울 때 애플리케이션 전체를 미리 번들링하지 않습니다. 네이티브 ESM 구조 덕분에 서버 준비 자체는 매우 빠릅니다(자세한 모듈 서빙 구조는 [Vite 네이티브 ESM 아키텍처](/posts/vite-native-esm-architecture/) 참고).

하지만 컴포넌트가 수백~천 개 이상인 프로젝트에서는 서버 기동 시간과 실제 첫 페이지 체감 속도 사이에 큰 간극이 생깁니다.

- **서버 기동 로그**: `VITE v5.4 ready in 150 ms`
- **첫 브라우저 접속**: `http://localhost:5173` 진입 후 화면이 렌더링되기까지 2~3초 대기

이 지연은 **네이티브 ESM의 연쇄 요청 폭포수(Network Waterfall)**와 서버 측 모듈 변환 대기가 겹치면서 발생합니다.

```mermaid
sequenceDiagram
    autonumber
    actor Browser as 브라우저
    participant Vite as Vite Dev Server (On-demand)
    Browser->>Vite: GET /index.html
    Vite-->>Browser: index.html 반환
    Browser->>Vite: GET /src/main.tsx
    Note over Vite: main.tsx 파싱 및 트랜스파일 대기
    Vite-->>Browser: main.tsx 반환 (하위 30개 import 발견)
    Browser->>Vite: App.tsx, router.tsx 등 30개 요청
    Note over Vite: 30개 모듈 변환 후 100개 추가 import 발견
    Browser->>Vite: 수백 개 하위 모듈 연쇄 요청 (1,500~3,000ms)
```

브라우저는 상위 모듈을 내려받아 파싱하기 전까지 그 안의 하위 `import` 목록을 알 수 없습니다. 따라서 의존성 트리가 깊을수록 `요청 -> 서버 변환 -> 응답 -> 하위 import 발견 -> 재요청`이 반복되며 첫 화면 렌더링이 길어집니다.

---

## 2. `server.warmup` 동작 원리와 적용하지 말아야 할 경우

Vite 5.0에서 도입된 `server.warmup`은 개발 서버가 포트를 바인딩한 직후, 브라우저 요청을 기다리지 않고 지정된 핵심 모듈을 백그라운드에서 미리 변환해 메모리 `ModuleGraph` 캐시에 적재하는 기능입니다.

```mermaid
flowchart TD
    A["pnpm dev 실행 및 포트 바인딩"] --> B["백그라운드 warmup 시작"]
    B --> C["clientFiles 선별 모듈 사전 변환"]
    C --> D["메모리 ModuleGraph 캐시 적재"]
    E["브라우저 첫 페이지 접속"] --> F{"캐시 히트 여부"}
    D -.-> F
    F -->|"Hit"| G["대기 없이 즉시 서빙"]
    F -->|"Miss"| H["On-demand 변환 수행"]
```

서버 시작 직후 개발자가 브라우저 탭을 열거나 새로고침하기까지의 짧은 유휴 시간 동안 핵심 진입 파일의 AST 파싱과 플러그인 변환이 끝나므로, 첫 접속 시 서버 측 변환 블로킹 시간이 크게 줄어듭니다.

### 언제 `server.warmup`을 쓰지 말아야 하는가

모든 Vite 프로젝트에 `server.warmup`을 추가할 필요는 없습니다.

- **소규모 프로젝트(모듈 수십 개 수준)**: On-demand 변환 자체가 이미 수십 밀리초 안에 끝난다면 워밍업 목록을 유지보수할 실익이 거의 없습니다.
- **개발자마다 진입 라우트가 제각각인 멀티 앱·거대 관리자 콘솔**: 공통 진입점이 얇고 각자 전혀 다른 기능 페이지로 바로 이동하는 구조에서는, 특정 페이지를 워밍업해도 캐시 히트율이 낮고 CPU·메모리만 소비합니다.
- **리소스가 빠듯한 원격 개발 컨테이너**: CPU 코어와 메모리가 제한된 환경에서는 백그라운드 워밍업이 의존성 사전 번들링이나 타입 체커 워커와 자원을 두고 경합해 오히려 초기 응답이 더뎌질 수 있습니다.

---

## 3. `clientFiles`·`ssrFiles` 선별 설정과 글롭(glob) 함정

`vite.config.ts`의 `server.warmup`에는 브라우저용 `clientFiles`와 SSR용 `ssrFiles`를 각각 지정할 수 있습니다.

```typescript
// vite.config.ts
import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

export default defineConfig({
  plugins: [react()],
  server: {
    port: 5173,
    // 개발 서버 초기 로딩 성능 튜닝
    warmup: {
      clientFiles: [
        // 1. 애플리케이션 핵심 진입점 및 전역 스타일
        './src/main.tsx',
        './src/App.tsx',
        './src/index.css',

        // 2. 초기 렌더링에 반드시 포함되는 최상위 레이아웃 및 라우터
        './src/routes/rootLayout.tsx',
        './src/routes/dashboard.tsx',

        // 3. 변환 비용이 크고 자주 사용되는 무거운 공통 컴포넌트
        './src/components/common/DataGrid.tsx',
        './src/components/common/ChartWidget.tsx',
        './src/components/ui/**/*.tsx'
      ],
      // SSR 프로젝트인 경우 서버 엔트리도 워밍업 지정 가능
      ssrFiles: [
        './src/entry-server.tsx'
      ]
    }
  }
});
```

> **운영 함정 주의**: `clientFiles: ['./src/**/*.tsx']`처럼 프로젝트 전체를 포괄하는 과도한 glob 패턴을 지정하면 안 됩니다. 수천 개 파일을 서버 시작과 동시에 모두 변환하느라 **CPU 사용량이 치솟고, 개발 서버가 빠르게 준비되는 Vite 본연의 장점이 사라지며, 당장 열지 않을 설정·결제·관리자 화면까지 메모리에 상주**하게 됩니다. 첫 화면(Default Landing Route)의 임계 렌더링 경로에 직접 걸리는 **30~50개 모듈 수준**으로 좁게 유지하는 것이 안전합니다.
{: .prompt-warning }

---

## 4. 전후 성능 벤치마크와 지표 해석

`server.warmup` 적용 전후의 차이를 확인하기 위해 1,200개 컴포넌트로 구성된 React + Vite 5 프로젝트에서 콜드 스타트 직후 첫 브라우저 진입 지표를 측정했습니다.

| 측정 지표 | Warmup 적용 전 | Warmup 적용 후 | 변화량 |
| :--- | :--- | :--- | :--- |
| **개발 서버 기동 시간 (Cold Start)** | 158 ms | 162 ms | +4 ms (+2.5%) |
| **첫 페이지 TTFB (Time to First Byte)** | 1,420 ms | 135 ms | **90.5% 단축** |
| **모듈 변환 블로킹 시간 (Transform Blocking)** | 1,280 ms | 42 ms (캐시 히트) | **96.7% 단축** |
| **DOMContentLoaded 완료 시점** | 1,650 ms | 198 ms | **88.0% 단축** |

```json
{
  "type": "bar",
  "data": {
    "labels": [
      "Cold Start",
      "첫 페이지 TTFB",
      "모듈 변환 블로킹",
      "DOMContentLoaded"
    ],
    "datasets": [
      {
        "label": "Warmup 적용 전 (ms)",
        "data": [158, 1420, 1280, 1650]
      },
      {
        "label": "Warmup 적용 후 (ms)",
        "data": [162, 135, 42, 198]
      }
    ]
  },
  "options": {
    "plugins": {
      "title": {
        "display": true,
        "text": "Vite server.warmup 적용 전후 초기 로딩 지표 비교 (ms)"
      }
    },
    "scales": {
      "y": {
        "beginAtZero": true,
        "title": {
          "display": true,
          "text": "소요 시간 (ms)"
        }
      }
    }
  }
}
```
{: .chart-js }

서버 기동 시간은 4ms 증가에 그쳤는데 첫 페이지 `DOMContentLoaded`가 1,650ms에서 198ms로 **88.0% 단축**된 이유는, 포트 바인딩을 막지 않고 백그라운드에서 워밍업이 진행되기 때문입니다. 단, 위 수치는 테스트 프로젝트와 콜드 캐시 조건에서 관찰한 값이며, 실제 개선 폭은 첫 라우트의 의존성 깊이와 로컬 CPU 성능에 따라 달라집니다.

---

## 5. `DEBUG=vite:warmup` 로그와 벤치마크 터미널 검증

설정한 `clientFiles`가 실제로 몇 개의 모듈을 얼마나 빠르게 사전 변환하는지 확인하려면 `DEBUG=vite:warmup` 플래그를 켜고 개발 서버를 실행합니다.

### 5.1 서버 기동 시 사전 변환(Pre-transform) 실행 로그

서버 기동 직후 선별된 **34개** 핵심 파일이 **72ms** 만에 백그라운드에서 사전 변환되어 모듈 그래프에 적재되는 로그입니다.

![server.warmup 옵션 적용 후 개발 서버 기동 시 모듈 사전 변환 완료 로그](/assets/images/2026-09-04/vite-server-startup-warmup-terminal.png)
_그림 1. `DEBUG=vite:warmup`으로 확인한 34개 핵심 모듈 사전 변환 완료 로그(72ms 소요)._

### 5.2 초기 로딩 레이턴시 벤치마크 비교 검증

Warmup 적용 전후의 첫 브라우저 요청 TTFB와 모듈 변환 블로킹 시간을 비교한 터미널 측정 화면입니다.

![Warmup 적용 전후 첫 페이지 로딩 레이턴시 및 TTFB 벤치마크 비교](/assets/images/2026-09-04/vite-page-load-benchmark-terminal.png)
_그림 2. Warmup 적용 전후의 서버 기동, 첫 페이지 TTFB, 모듈 변환 지연 시간 비교 결과._

---

## 6. 정리 및 워밍업 튜닝 체크리스트

`server.warmup`은 Vite의 빠른 서버 기동성을 유지하면서 대규모 프로젝트의 첫 페이지 체감 지연을 줄여 줍니다. 핵심은 "많이 넣는 것"이 아니라 "첫 화면의 임계 경로만 정확히 골라 넣는 것"입니다.

설정을 다듬을 때 아래 네 가지 항목을 점검해 보시기 바랍니다.

- [ ] `clientFiles`에 `./src/**/*.tsx` 같은 포괄적인 glob 대신 첫 화면 진입점, 공통 레이아웃, 라우터 등 핵심 30~50개 모듈만 선별했는가?
- [ ] `@tanstack/react-table`, `echarts`, `monaco-editor`처럼 초기 화면에서 바로 마운트되는 무거운 래퍼 컴포넌트가 워밍업 대상에 포함되었는가?
- [ ] `DEBUG=vite:warmup pnpm dev`로 실제 사전 변환된 파일 개수와 소요 시간을 확인해, 불필요하게 딸려 오는 하위 모듈이 없는지 점검했는가?
- [ ] 동일한 콜드 캐시 조건에서 적용 전후의 서버 기동 시간과 첫 페이지 TTFB·`DOMContentLoaded`를 분리 측정해 체감 개선을 확인했는가?

{% linkpreview "https://vite.dev/config/server-options.html" %}

{% linkpreview "https://vite.dev/guide/performance.html" %}
